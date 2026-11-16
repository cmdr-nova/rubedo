//// Bedrock Converse over the shared streaming pump. Unlike SSE, AWS binary
//// framing and the reducer must both finish at HTTP EOF before a completed
//// turn (and its tool proposals) can leave this module.

import albedo/harness/extensions/bedrock/converse_stream
import albedo/harness/sdk/network_context
import albedo/openai_api
import albedo/openai_api/stream
import albedo/openai_api/stream_http
import albedo/openai_api/types
import aws_event_stream as eventstream
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

const max_frame_bytes = 8_388_608

pub fn exchange(
  exchange: openai_api.Exchange,
  reducer: stream.Reducer,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  use _ <- result.try(validate(exchange))
  stream_http.exchange(
    openai_api.to_pump(exchange),
    network_context.transport(),
    wire(),
    reducer,
    on_event,
  )
}

fn wire() -> stream_http.Wire(eventstream.Decoder, eventstream.Message) {
  stream_http.Wire(
    start: fn(max_bytes) {
      eventstream.new_with_limit(int.min(max_bytes, max_frame_bytes))
    },
    feed: fn(decoder, bytes) {
      eventstream.feed(decoder, bytes) |> result.map_error(frame_error)
    },
    finish: fn(decoder) {
      eventstream.finish(decoder)
      |> result.map_error(frame_error)
      |> result.map(fn(_) { [] })
    },
    payload: event_payload,
    body: fn(headers) {
      case binary_stream(headers) {
        True -> stream_http.Pump
        False ->
          stream_http.Refuse(
            "expected application/vnd.amazon.eventstream response",
          )
      }
    },
    // Converse defers tool validation and publication to finish, so a reducer
    // that completed early would pool a response with unread metadata, errors,
    // or broken frames.
    settle: stream_http.OnlyAtEnd("Converse reducer completed before HTTP EOF"),
    discard_on_error: True,
  )
}

fn validate(exchange: openai_api.Exchange) -> Result(Nil, types.Error) {
  case exchange.timeout_ms <= 0 || exchange.max_event_bytes < 16 {
    True ->
      Error(types.InvalidRequest("timeouts and frame limits must be positive"))
    False ->
      case exchange.first_event_timeout_ms {
        Some(budget) if budget <= 0 ->
          Error(types.InvalidRequest("first event timeout must be positive"))
        _ -> Ok(Nil)
      }
  }
}

fn binary_stream(headers: List(#(String, String))) -> Bool {
  list.any(headers, fn(header) {
    string.lowercase(header.0) == "content-type"
    && {
      header.1
      |> string.split(";")
      |> list.first
      |> result.unwrap("")
      |> string.trim
      |> string.lowercase
    }
    == "application/vnd.amazon.eventstream"
  })
}

/// One nonstreaming Converse POST. Production model loops use exchange; this
/// helper shares the request/turn wire contract without event framing.
pub fn exchange_sync(
  exchange: openai_api.Exchange,
  model: String,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  use _ <- result.try(validate(exchange))
  stream_http.with_body(
    openai_api.to_pump(exchange),
    network_context.transport(),
    int.min(exchange.max_event_bytes, max_frame_bytes),
    True,
    on_event,
    fn(body) {
      use turn <- result.try(converse_stream.decode_response_for_model(
        model,
        body,
      ))
      use _ <- result.try(meter(turn, on_event))
      Ok(turn)
    },
  )
}

fn meter(
  turn: types.Turn,
  on_event: fn(types.Event) -> types.Control,
) -> Result(Nil, types.Error) {
  case turn.usage {
    Some(usage) ->
      stream_http.notify(
        [types.Metered(usage, Some(usage.input_tokens + usage.output_tokens))],
        on_event,
      )
    None -> Ok(Nil)
  }
}

fn event_payload(message: eventstream.Message) -> Result(String, types.Error) {
  use message_type <- result.try(string_header(message, ":message-type"))
  use payload <- result.try(
    eventstream.payload_text(message)
    |> result.replace_error(types.InvalidEvent(
      "event-stream payload is not UTF-8",
    )),
  )
  case message_type {
    "event" -> {
      use event_type <- result.try(string_header(message, ":event-type"))
      use value <- result.try(
        json.parse(payload, decode.dynamic)
        |> result.replace_error(types.InvalidEvent(
          "invalid JSON in event-stream payload",
        )),
      )
      Ok(
        json.object([#(event_type, types.encode_value(value))])
        |> json.to_string,
      )
    }
    "exception" -> {
      use exception <- result.try(string_header(message, ":exception-type"))
      Error(exception_error(exception, payload))
    }
    "error" -> {
      use code <- result.try(string_header(message, ":error-code"))
      let detail = case eventstream.string_header(message, ":error-message") {
        Ok(text) -> text
        Error(_) -> payload
      }
      Error(exception_error(code, detail))
    }
    _ ->
      Error(types.InvalidEvent(
        "unknown event-stream message type: " <> message_type,
      ))
  }
}

/// An exception frame, named the way AWS names it.
fn exception_error(name: String, payload: String) -> types.Error {
  let original =
    json.parse(payload, decode.dynamic)
    |> result.map(converse_stream.payload_status)
    |> result.unwrap(None)
  types.Refused(
    converse_stream.exception(name, original),
    original,
    name <> ": " <> payload,
  )
}

fn string_header(
  message: eventstream.Message,
  name: String,
) -> Result(String, types.Error) {
  eventstream.string_header(message, name)
  |> result.map_error(fn(error) {
    case error {
      eventstream.MissingHeader(name) ->
        types.InvalidEvent("event-stream is missing header: " <> name)
      eventstream.NotAString(name) ->
        types.InvalidEvent("event-stream header is not a string: " <> name)
    }
  })
}

fn frame_error(error: eventstream.FrameError) -> types.Error {
  case error {
    eventstream.TooLarge -> types.EventTooLarge
    malformed -> types.InvalidEvent(eventstream.describe(malformed))
  }
}
