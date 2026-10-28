//// Bedrock Converse over the shared streaming pump. Unlike SSE, AWS binary
//// framing and the reducer must both finish at HTTP EOF before a completed
//// turn (and its tool proposals) can leave this module.

import albedo/harness/extensions/bedrock/converse_stream
import albedo/harness/extensions/bedrock/eventstream
import albedo/openai_api
import albedo/openai_api/stream
import albedo/openai_api/stream_http
import albedo/openai_api/types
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
  stream_http.exchange(openai_api.to_pump(exchange), wire(), reducer, on_event)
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
  use message_type <- result.try(
    eventstream.string_header(message, ":message-type")
    |> result.map_error(types.InvalidEvent),
  )
  use payload <- result.try(
    eventstream.payload_text(message) |> result.map_error(types.InvalidEvent),
  )
  case message_type {
    "event" -> {
      use event_type <- result.try(
        eventstream.string_header(message, ":event-type")
        |> result.map_error(types.InvalidEvent),
      )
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
      use exception <- result.try(
        eventstream.string_header(message, ":exception-type")
        |> result.map_error(types.InvalidEvent),
      )
      Error(exception_error(exception, payload))
    }
    "error" -> {
      use code <- result.try(
        eventstream.string_header(message, ":error-code")
        |> result.map_error(types.InvalidEvent),
      )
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

/// Keep AWS failure status semantics; throttling remains 429 for the
/// existing account-rotation policy. Unknown faults remain provider errors.
fn exception_error(name: String, payload: String) -> types.Error {
  let body = name <> ": " <> payload
  case string.lowercase(name) {
    "throttlingexception" | "throttling" | "toomanyrequestsexception" ->
      types.HttpError(429, body)
    "serviceunavailableexception" | "serviceunavailable" ->
      types.HttpError(503, body)
    "modeltimeoutexception" -> types.HttpError(504, body)
    "internalserverexception" | "internalfailure" | "internalservererror" ->
      types.HttpError(500, body)
    "modelstreamerrorexception" -> {
      case
        json.parse(
          payload,
          decode.field("originalStatusCode", decode.int, decode.success),
        )
      {
        Ok(status) if status >= 400 && status <= 599 ->
          types.HttpError(status, body)
        _ -> types.ProviderError(body)
      }
    }
    "validationexception" -> types.HttpError(400, body)
    "accessdeniedexception" -> types.HttpError(403, body)
    "resourcenotfoundexception" -> types.HttpError(404, body)
    "modelnotreadyexception" -> types.HttpError(429, body)
    _ -> types.ProviderError(body)
  }
}

fn frame_error(message: String) -> types.Error {
  case
    string.contains(message, "exceed") && string.contains(message, "size limit")
  {
    True -> types.EventTooLarge
    False -> types.InvalidEvent(message)
  }
}
