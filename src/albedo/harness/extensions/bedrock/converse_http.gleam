//// Bedrock ConverseStream over the shared owned HTTP connection. Unlike SSE,
//// AWS binary framing and the reducer must both finish at HTTP EOF before a
//// completed turn (and its tool proposals) can leave this module.

import albedo/clock
import albedo/harness/extensions/bedrock/converse_stream
import albedo/harness/extensions/bedrock/eventstream
import albedo/openai_api
import albedo/openai_api/stream
import albedo/openai_api/transport
import albedo/openai_api/types
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const max_frame_bytes = 8_388_608

const max_error_bytes = 65_536

type Wait {
  Wait(idle_ms: Int, first_event: Option(#(Int, Int)))
}

/// This binary pump always requires application/vnd.amazon.eventstream on a
/// successful response. Exchange.require_event_stream is an SSE-only option.
pub fn exchange(
  exchange: openai_api.Exchange,
  reducer: stream.Reducer,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  use _ <- result.try(validate(exchange))
  let exchange = capped(exchange, transport.budget_cap())
  let sent = clock.monotonic_ms()
  let wait =
    Wait(
      exchange.timeout_ms,
      option.map(exchange.first_event_timeout_ms, fn(budget) {
        #(sent + budget, budget)
      }),
    )
  use connection <- result.try(
    transport.open(
      exchange.url,
      exchange.headers,
      exchange.body,
      exchange.timeout_ms,
    )
    |> result.map_error(transport_error(
      _,
      types.Connecting,
      exchange.timeout_ms,
    )),
  )
  use <- transport.with_connection_discard_errors(connection)
  use first <- result.try(receive(connection, wait, types.AwaitingHeaders))
  case first {
    transport.Headers(status, headers, final) -> {
      use _ <- result.try(notify([types.Responded(status)], on_event))
      case status >= 200 && status < 300 {
        False -> http_error(connection, wait, status, final, [], 0)
        True -> {
          use _ <- result.try(case binary_stream(headers) {
            True -> Ok(Nil)
            False ->
              Error(types.InvalidEvent(
                "expected application/vnd.amazon.eventstream response",
              ))
          })
          case final {
            True -> Error(types.UnexpectedEnd)
            False ->
              pump(
                connection,
                wait,
                types.AwaitingFirstEvent,
                eventstream.new_with_limit(int.min(
                  exchange.max_event_bytes,
                  max_frame_bytes,
                )),
                reducer,
                Thinking(0, sent, None),
                on_event,
              )
          }
        }
      }
    }
    _ -> Error(types.InvalidEvent("HTTP data arrived before headers"))
  }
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

fn capped(exchange: openai_api.Exchange, cap: Int) -> openai_api.Exchange {
  case cap > 0 {
    False -> exchange
    True ->
      openai_api.Exchange(
        ..exchange,
        timeout_ms: int.min(exchange.timeout_ms, cap),
        first_event_timeout_ms: option.map(
          exchange.first_event_timeout_ms,
          int.min(_, cap),
        ),
      )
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

fn pump(
  connection: transport.Connection,
  wait: Wait,
  phase: types.TimeoutPhase,
  decoder: eventstream.Decoder,
  reducer: stream.Reducer,
  thinking: Thinking,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  use message <- result.try(receive(connection, wait, phase))
  case message {
    transport.Data(bytes, final) -> {
      let now = clock.monotonic_ms()
      use #(decoder, messages) <- result.try(
        eventstream.feed(decoder, bytes) |> result.map_error(frame_error),
      )
      use #(reducer, thinking) <- result.try(deliver(
        reducer,
        thinking,
        now,
        messages,
        on_event,
      ))
      case final {
        True -> {
          use _ <- result.try(
            eventstream.finish(decoder) |> result.map_error(frame_error),
          )
          reducer.finish() |> result.map(timed(_, thinking, now))
        }
        False ->
          pump(
            connection,
            wait,
            case messages {
              [] -> phase
              _ -> types.Streaming
            },
            decoder,
            reducer,
            thinking,
            on_event,
          )
      }
    }
    _ -> Error(types.InvalidEvent("unexpected HTTP headers inside stream"))
  }
}

fn deliver(
  reducer: stream.Reducer,
  thinking: Thinking,
  now: Int,
  messages: List(eventstream.Message),
  on_event: fn(types.Event) -> types.Control,
) -> Result(#(stream.Reducer, Thinking), types.Error) {
  case messages {
    [] -> Ok(#(reducer, thinking))
    [message, ..rest] -> {
      use payload <- result.try(event_payload(message))
      use #(reducer, updates, turn) <- result.try(reducer.feed(payload))
      // Converse's reducer has to defer tool validation and publication to
      // finish. Reject an accidentally terminal reducer rather than pooling
      // a response that still has unread metadata, errors, or broken frames.
      use _ <- result.try(case turn {
        None -> Ok(Nil)
        Some(_) ->
          Error(types.InvalidEvent("Converse reducer completed before HTTP EOF"))
      })
      use _ <- result.try(notify(updates, on_event))
      let thinking = list.fold(updates, thinking, fn(t, e) { think(t, e, now) })
      deliver(reducer, thinking, now, rest, on_event)
    }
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

fn notify(
  events: List(types.Event),
  on_event: fn(types.Event) -> types.Control,
) -> Result(Nil, types.Error) {
  list.try_each(events, fn(event) {
    case on_event(event) {
      types.Continue -> Ok(Nil)
      types.Stop -> Error(types.Cancelled)
    }
  })
}

type Thinking {
  Thinking(total: Int, last: Int, since: Option(Int))
}

fn think(thinking: Thinking, event: types.Event, now: Int) -> Thinking {
  case event, thinking.since {
    types.ThinkingDelta(_), None ->
      Thinking(..thinking, since: Some(thinking.last))
    types.ThinkingDelta(_), Some(_) -> thinking
    _, Some(_) -> Thinking(elapsed(thinking, now), now, None)
    _, None -> Thinking(..thinking, last: now)
  }
}

fn timed(turn: types.Turn, thinking: Thinking, now: Int) -> types.Turn {
  case elapsed(thinking, now) {
    0 -> turn
    total -> types.Turn(..turn, thought_ms: Some(total))
  }
}

fn elapsed(thinking: Thinking, now: Int) -> Int {
  case thinking.since {
    Some(since) -> thinking.total + now - since
    None -> thinking.total
  }
}

fn receive(
  connection: transport.Connection,
  wait: Wait,
  phase: types.TimeoutPhase,
) -> Result(transport.Message, types.Error) {
  case wait.first_event, phase {
    Some(#(deadline, total)), types.AwaitingHeaders
    | Some(#(deadline, total)), types.AwaitingFirstEvent
    ->
      transport.receive_until(connection, deadline)
      |> result.map_error(transport_error(_, phase, total))
    _, types.Streaming ->
      transport.receive(connection)
      |> result.map_error(transport_error(_, phase, wait.idle_ms))
    _, _ ->
      transport.receive_within(connection, wait.idle_ms)
      |> result.map_error(transport_error(_, phase, wait.idle_ms))
  }
}

fn transport_error(
  error: transport.Error,
  phase: types.TimeoutPhase,
  waited_ms: Int,
) -> types.Error {
  case error {
    transport.InvalidUrl -> types.InvalidRequest("invalid HTTP endpoint")
    transport.RequestRefused(message) -> types.InvalidRequest(message)
    transport.TransportError(message) -> types.ConnectionError(message)
    transport.TimedOut -> types.Timeout(phase, waited_ms)
  }
}

fn http_error(
  connection: transport.Connection,
  wait: Wait,
  status: Int,
  final: Bool,
  chunks: List(BitArray),
  size: Int,
) -> Result(a, types.Error) {
  case final || size >= max_error_bytes {
    True -> {
      let body =
        chunks
        |> list.reverse
        |> bit_array.concat
        |> bit_array.to_string
        |> result.unwrap("<non-UTF-8 response body>")
      Error(types.HttpError(status, body))
    }
    False -> {
      use message <- result.try(receive(
        connection,
        wait,
        types.AwaitingFirstEvent,
      ))
      case message {
        transport.Data(bytes, final) -> {
          let remaining = max_error_bytes - size
          let bytes = case bit_array.byte_size(bytes) > remaining {
            True -> bit_array.slice(bytes, 0, remaining) |> result.unwrap(<<>>)
            False -> bytes
          }
          http_error(
            connection,
            wait,
            status,
            final,
            [bytes, ..chunks],
            size + bit_array.byte_size(bytes),
          )
        }
        _ -> Error(types.HttpError(status, "unexpected response framing"))
      }
    }
  }
}

/// One nonstreaming Converse POST. Production model loops use exchange;
/// this helper shares the request/turn wire contract without SSE framing.
pub fn exchange_sync(
  exchange: openai_api.Exchange,
  model: String,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  use _ <- result.try(validate(exchange))
  let exchange = capped(exchange, transport.budget_cap())
  let sent = clock.monotonic_ms()
  let wait =
    Wait(
      exchange.timeout_ms,
      option.map(exchange.first_event_timeout_ms, fn(budget) {
        #(sent + budget, budget)
      }),
    )
  use connection <- result.try(
    transport.open(
      exchange.url,
      exchange.headers,
      exchange.body,
      exchange.timeout_ms,
    )
    |> result.map_error(transport_error(
      _,
      types.Connecting,
      exchange.timeout_ms,
    )),
  )
  use <- transport.with_connection_discard_errors(connection)
  use message <- result.try(receive(connection, wait, types.AwaitingHeaders))
  case message {
    transport.Headers(status, _, final) -> {
      use _ <- result.try(notify([types.Responded(status)], on_event))
      case status >= 200 && status < 300 {
        False -> http_error(connection, wait, status, final, [], 0)
        True -> {
          use bytes <- result.try(collect_json(
            connection,
            wait,
            types.AwaitingFirstEvent,
            final,
            [],
            0,
            int.min(exchange.max_event_bytes, max_frame_bytes),
          ))
          use body <- result.try(
            bit_array.to_string(bytes)
            |> result.replace_error(types.InvalidEvent(
              "Converse response is not UTF-8",
            )),
          )
          use turn <- result.try(converse_stream.decode_response_for_model(
            model,
            body,
          ))
          use _ <- result.try(notify(
            case turn.usage {
              Some(usage) -> [
                types.Metered(
                  usage,
                  Some(usage.input_tokens + usage.output_tokens),
                ),
              ]
              None -> []
            },
            on_event,
          ))
          Ok(turn)
        }
      }
    }
    _ -> Error(types.InvalidEvent("HTTP data arrived before headers"))
  }
}

fn collect_json(
  connection: transport.Connection,
  wait: Wait,
  phase: types.TimeoutPhase,
  final: Bool,
  chunks: List(BitArray),
  size: Int,
  limit: Int,
) -> Result(BitArray, types.Error) {
  case final {
    True -> Ok(chunks |> list.reverse |> bit_array.concat)
    False -> {
      use message <- result.try(receive(connection, wait, phase))
      case message {
        transport.Data(bytes, final) -> {
          let size = size + bit_array.byte_size(bytes)
          case size > limit {
            True -> Error(types.EventTooLarge)
            False ->
              collect_json(
                connection,
                wait,
                case bytes {
                  <<>> -> phase
                  _ -> types.Streaming
                },
                final,
                [bytes, ..chunks],
                size,
                limit,
              )
          }
        }
        _ ->
          Error(types.InvalidEvent(
            "unexpected HTTP headers inside Converse response",
          ))
      }
    }
  }
}
