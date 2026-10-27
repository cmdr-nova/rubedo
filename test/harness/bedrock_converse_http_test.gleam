//// Real loopback HTTP tests for the binary ConverseStream pump. The fixture
//// owns a random port and records closure; reducers publish tools only at EOF.

import albedo/clock
import albedo/harness/extensions/bedrock/converse_http
import albedo/harness/extensions/bedrock/converse_stream
import albedo/openai_api
import albedo/openai_api/stream
import albedo/openai_api/types
import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree
import gleeunit/should

type Fixture

type Action {
  Headers
  Send(BitArray)
  Raw(BitArray)
  Delay(Int)
  Finish
  ReceiveRequest
  Disconnect
}

@external(erlang, "albedo_bedrock_converse_http_fixture", "start")
fn start(status: Int, content_type: String, actions: List(Action)) -> Fixture

@external(erlang, "albedo_bedrock_converse_http_fixture", "url")
fn url(fixture: Fixture) -> String

@external(erlang, "albedo_bedrock_converse_http_fixture", "stop")
fn stop(fixture: Fixture) -> Nil

@external(erlang, "albedo_bedrock_converse_http_fixture", "await_closed")
fn await_closed(fixture: Fixture) -> Bool

@external(erlang, "albedo_bedrock_converse_http_fixture", "frame")
fn frame(headers: List(#(String, String)), payload: BitArray) -> BitArray

@external(erlang, "albedo_bedrock_converse_http_fixture", "record")
fn record(event: types.Event) -> Nil

@external(erlang, "albedo_bedrock_converse_http_fixture", "events")
fn events() -> List(types.Event)

@external(erlang, "albedo_bedrock_converse_http_fixture", "clear_events")
fn clear_events() -> Nil

const content_type = "application/vnd.amazon.eventstream"

fn event(name: String, payload: String) -> BitArray {
  frame(
    [#(":message-type", "event"), #(":event-type", name)],
    bit_array.from_string(payload),
  )
}

fn request(fixture: Fixture) -> openai_api.Exchange {
  openai_api.Exchange(
    url(fixture),
    [],
    string_tree.new(),
    2000,
    None,
    8 * 1024 * 1024,
    True,
  )
}

fn keep(event: types.Event) -> types.Control {
  record(event)
  types.Continue
}

fn turn() -> types.Turn {
  types.Turn(
    None,
    [],
    [types.ToolCall("call", "tool", "{}")],
    Some(usage()),
    types.ToolCalls,
    None,
    [],
  )
}

fn usage() -> types.Usage {
  types.Usage(3, 2, None, None, None, None, None)
}

/// A small reducer isolates the pump contract from the Converse state machine.
/// It recognizes only outer-key envelopes and refuses finalization without
/// the stop and usage metadata events, like the actual Converse reducer.
fn reducer() -> stream.Reducer {
  stream.wrap(#(False, False), reduce, fn(state) {
    case state {
      #(True, True) -> Ok(turn())
      _ -> Error(types.UnexpectedEnd)
    }
  })
}

fn reduce(
  state: #(Bool, Bool),
  payload: String,
) -> Result(
  #(#(Bool, Bool), List(types.Event), Option(types.Turn)),
  types.Error,
) {
  use value <- result.try(
    json.parse(payload, decode.dynamic)
    |> result.replace_error(types.InvalidEvent("invalid wrapped JSON")),
  )
  let name = case
    decode.run(value, decode.field("text", decode.dynamic, decode.success))
  {
    Ok(_) -> "text"
    Error(_) ->
      case
        decode.run(
          value,
          decode.field("thinking", decode.dynamic, decode.success),
        )
      {
        Ok(_) -> "thinking"
        Error(_) ->
          case
            decode.run(
              value,
              decode.field("messageStop", decode.dynamic, decode.success),
            )
          {
            Ok(_) -> "stop"
            Error(_) ->
              case
                decode.run(
                  value,
                  decode.field("metadata", decode.dynamic, decode.success),
                )
              {
                Ok(_) -> "metadata"
                Error(_) -> "unknown"
              }
          }
      }
  }
  case name {
    "text" -> Ok(#(state, [types.TextDelta(0, 0, "hello")], None))
    "thinking" -> Ok(#(state, [types.ThinkingDelta("thought")], None))
    "stop" -> Ok(#(#(True, state.1), [], None))
    "metadata" ->
      Ok(#(
        #(state.0, True),
        [
          types.Metered(usage(), Some(5)),
          types.Served(Some("version"), Some("trace")),
        ],
        None,
      ))
    _ -> Error(types.InvalidEvent("unknown test event"))
  }
}

fn complete() -> BitArray {
  bit_array.concat([
    event("text", "{}"),
    event("messageStop", "{}"),
    event("metadata", "{}"),
  ])
}

pub fn fragmented_binary_frames_deliver_callbacks_and_finish_only_at_eof_test() -> Nil {
  clear_events()
  let bytes = complete()
  let assert Ok(prefix) = bit_array.slice(bytes, 0, 7)
  let assert Ok(rest) =
    bit_array.slice(bytes, 7, bit_array.byte_size(bytes) - 7)
  let fixture =
    start(200, "Application/Vnd.Amazon.Eventstream; charset=utf-8", [
      Headers,
      Send(prefix),
      Delay(10),
      Send(rest),
      Finish,
    ])
  converse_http.exchange(request(fixture), reducer(), keep)
  |> should.equal(Ok(turn()))
  events()
  |> should.equal([
    types.Responded(200),
    types.TextDelta(0, 0, "hello"),
    types.Metered(usage(), Some(5)),
    types.Served(Some("version"), Some("trace")),
  ])
  stop(fixture)
}

pub fn binary_content_type_is_required_even_if_sse_requirement_is_disabled_test() -> Nil {
  let fixture = start(200, "text/event-stream", [Headers])
  let exchange =
    openai_api.Exchange(..request(fixture), require_event_stream: False)
  let assert Error(types.InvalidEvent(reason)) =
    converse_http.exchange(exchange, reducer(), fn(_) { types.Continue })
  string.contains(reason, "application/vnd.amazon.eventstream")
  |> should.be_true
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn non_success_json_errors_are_bounded_and_close_test() -> Nil {
  let fixture =
    start(429, "application/json", [
      Headers,
      Send(bit_array.from_string(string.repeat("x", 100_000))),
    ])
  let assert Error(types.HttpError(429, body)) =
    converse_http.exchange(request(fixture), reducer(), fn(_) { types.Continue })
  string.byte_size(body) |> should.equal(65_536)
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn aws_exceptions_and_error_messages_reach_existing_retry_types_test() -> Nil {
  use #(kind, name_header, name, status) <- list.each([
    #("exception", ":exception-type", "throttlingException", 429),
    #("exception", ":exception-type", "internalServerException", 500),
    #("exception", ":exception-type", "modelTimeoutException", 504),
    #("exception", ":exception-type", "serviceUnavailableException", 503),
    #("exception", ":exception-type", "validationException", 400),
    #("error", ":error-code", "InternalFailure", 500),
  ])
  let bytes =
    frame([#(":message-type", kind), #(name_header, name)], <<
      "{\"message\":\"failure\"}",
    >>)
  let fixture = start(200, content_type, [Headers, Send(bytes)])
  let assert Error(types.HttpError(actual, body)) =
    converse_http.exchange(request(fixture), reducer(), fn(_) { types.Continue })
  actual |> should.equal(status)
  string.contains(body, name) |> should.be_true
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn unknown_exceptions_are_not_ignored_after_completed_messages_test() -> Nil {
  let failure =
    frame(
      [#(":message-type", "exception"), #(":exception-type", "newFailure")],
      <<"{}">>,
    )
  let fixture =
    start(200, content_type, [
      Headers,
      Send(complete()),
      Delay(10),
      Send(failure),
      Finish,
    ])
  let assert Error(types.ProviderError(body)) =
    converse_http.exchange(request(fixture), reducer(), fn(_) { types.Continue })
  string.contains(body, "newFailure") |> should.be_true
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn cancellation_at_headers_closes_owned_connection_test() -> Nil {
  let fixture = start(200, content_type, [Headers])
  converse_http.exchange(request(fixture), reducer(), fn(_) { types.Stop })
  |> should.equal(Error(types.Cancelled))
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn cancellation_at_delta_closes_partial_response_test() -> Nil {
  let fixture = start(200, content_type, [Headers, Send(event("text", "{}"))])
  converse_http.exchange(request(fixture), reducer(), fn(e) {
    case e {
      types.TextDelta(..) -> types.Stop
      _ -> types.Continue
    }
  })
  |> should.equal(Error(types.Cancelled))
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn cancellation_at_metadata_cannot_publish_tool_proposals_test() -> Nil {
  let fixture = start(200, content_type, [Headers, Send(complete()), Finish])
  converse_http.exchange(request(fixture), reducer(), fn(e) {
    case e {
      types.Metered(..) -> types.Stop
      _ -> types.Continue
    }
  })
  |> should.equal(Error(types.Cancelled))
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn incomplete_frames_after_metadata_cannot_publish_tool_proposals_test() -> Nil {
  let bytes = bit_array.append(complete(), <<1, 2, 3>>)
  let fixture = start(200, content_type, [Headers, Send(bytes), Finish])
  let assert Error(types.InvalidEvent(reason)) =
    converse_http.exchange(request(fixture), reducer(), fn(_) { types.Continue })
  string.contains(reason, "inside a frame") |> should.be_true
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn message_stop_without_metadata_is_not_a_completed_turn_test() -> Nil {
  let fixture =
    start(200, content_type, [Headers, Send(event("messageStop", "{}")), Finish])
  converse_http.exchange(request(fixture), reducer(), fn(_) { types.Continue })
  |> should.equal(Error(types.UnexpectedEnd))
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn http_disconnect_before_terminator_cannot_publish_tool_proposals_test() -> Nil {
  let fixture =
    start(200, content_type, [Headers, Send(complete()), Disconnect])
  let assert Error(types.ConnectionError(_)) =
    converse_http.exchange(request(fixture), reducer(), fn(_) { types.Continue })
  stop(fixture)
}

pub fn first_event_budget_covers_headers_and_incomplete_first_frame_test() -> Nil {
  let bytes = event("text", "{}")
  let assert Ok(prefix) = bit_array.slice(bytes, 0, 11)
  let fixture = start(200, content_type, [Delay(80), Headers, Send(prefix)])
  let exchange =
    openai_api.Exchange(..request(fixture), first_event_timeout_ms: Some(200))
  converse_http.exchange(exchange, reducer(), fn(_) { types.Continue })
  |> should.equal(Error(types.Timeout(types.AwaitingFirstEvent, 200)))
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn awaiting_headers_keeps_its_timeout_phase_test() -> Nil {
  let fixture = start(200, content_type, [])
  let exchange =
    openai_api.Exchange(..request(fixture), first_event_timeout_ms: Some(200))
  converse_http.exchange(exchange, reducer(), fn(_) { types.Continue })
  |> should.equal(Error(types.Timeout(types.AwaitingHeaders, 200)))
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn a_streaming_pause_is_not_the_first_event_timeout_test() -> Nil {
  let fixture =
    start(200, content_type, [
      Headers,
      Send(event("text", "{}")),
      Delay(250),
      Send(
        bit_array.concat([event("messageStop", "{}"), event("metadata", "{}")]),
      ),
      Finish,
    ])
  let exchange =
    openai_api.Exchange(..request(fixture), first_event_timeout_ms: Some(200))
  converse_http.exchange(exchange, reducer(), fn(_) { types.Continue })
  |> should.equal(Ok(turn()))
  stop(fixture)
}

pub fn thinking_delta_sets_thought_ms_and_preserves_metering_test() -> Nil {
  clear_events()
  let fixture =
    start(200, content_type, [
      Headers,
      Delay(30),
      Send(event("thinking", "{}")),
      Delay(30),
      Send(complete()),
      Finish,
    ])
  let assert Ok(result) =
    converse_http.exchange(request(fixture), reducer(), keep)
  let assert Some(ms) = result.thought_ms
  assert ms >= 40
  events()
  |> list.any(fn(e) {
    case e {
      types.Metered(..) -> True
      _ -> False
    }
  })
  |> should.be_true
  stop(fixture)
}

pub fn configured_frame_budget_is_applied_before_payload_buffering_test() -> Nil {
  let fixture =
    start(200, content_type, [
      Headers,
      Send(event("text", string.repeat("x", 1000))),
    ])
  let exchange = openai_api.Exchange(..request(fixture), max_event_bytes: 100)
  converse_http.exchange(exchange, reducer(), fn(_) { types.Continue })
  |> should.equal(Error(types.EventTooLarge))
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn reducer_must_not_complete_before_http_eof_test() -> Nil {
  let early =
    stream.Reducer(fn(_) { Ok(#(reducer(), [], Some(turn()))) }, fn() {
      Ok(turn())
    })
  let fixture = start(200, content_type, [Headers, Send(event("text", "{}"))])
  let assert Error(types.InvalidEvent(reason)) =
    converse_http.exchange(request(fixture), early, fn(_) { types.Continue })
  string.contains(reason, "before HTTP EOF") |> should.be_true
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

fn native_tool_stream() -> BitArray {
  bit_array.concat([
    event("messageStart", "{\"role\":\"assistant\"}"),
    event(
      "contentBlockStart",
      "{\"contentBlockIndex\":0,\"start\":{\"toolUse\":{\"toolUseId\":\"id\",\"name\":\"lookup\"}}}",
    ),
    event(
      "contentBlockDelta",
      "{\"contentBlockIndex\":0,\"delta\":{\"toolUse\":{\"input\":\"{}\"}}}",
    ),
    event("contentBlockStop", "{\"contentBlockIndex\":0}"),
    event("messageStop", "{\"stopReason\":\"tool_use\"}"),
    event(
      "metadata",
      "{\"usage\":{\"inputTokens\":1,\"outputTokens\":2,\"totalTokens\":3}}",
    ),
  ])
}

pub fn native_converse_reducer_receives_text_and_metadata_test() -> Nil {
  clear_events()
  let bytes =
    bit_array.concat([
      event("messageStart", "{\"role\":\"assistant\"}"),
      event(
        "contentBlockDelta",
        "{\"contentBlockIndex\":0,\"delta\":{\"text\":\"hi\"}}",
      ),
      event("contentBlockStop", "{\"contentBlockIndex\":0}"),
      event("messageStop", "{\"stopReason\":\"end_turn\"}"),
      event(
        "metadata",
        "{\"usage\":{\"inputTokens\":1,\"outputTokens\":2,\"totalTokens\":3}}",
      ),
    ])
  let fixture = start(200, content_type, [Headers, Send(bytes), Finish])
  let assert Ok(result) =
    converse_http.exchange(request(fixture), converse_stream.reducer(), keep)
  result.finish |> should.equal(types.Complete)
  result.tool_calls |> should.equal([])
  let assert Some(usage) = result.usage
  usage.input_tokens |> should.equal(1)
  usage.output_tokens |> should.equal(2)
  events()
  |> list.any(fn(e) {
    case e {
      types.TextDelta(0, 0, "hi") -> True
      _ -> False
    }
  })
  |> should.be_true
  stop(fixture)
}

pub fn native_converse_tool_proposals_wait_for_clean_http_eof_test() -> Nil {
  let fixture =
    start(200, content_type, [
      Headers,
      Send(native_tool_stream()),
      Delay(40),
      Finish,
    ])
  let assert Ok(result) =
    converse_http.exchange(request(fixture), converse_stream.reducer(), fn(_) {
      types.Continue
    })
  result.tool_calls |> should.equal([types.ToolCall("id", "lookup", "{}")])
  result.finish |> should.equal(types.ToolCalls)
  stop(fixture)
}

pub fn native_converse_tool_proposals_are_discarded_on_late_exception_test() -> Nil {
  clear_events()
  let exception =
    frame(
      [
        #(":message-type", "exception"),
        #(":exception-type", "internalServerException"),
      ],
      <<"{}">>,
    )
  let fixture =
    start(200, content_type, [
      Headers,
      Send(native_tool_stream()),
      Delay(10),
      Send(exception),
      Finish,
    ])
  let assert Error(types.HttpError(500, _)) =
    converse_http.exchange(request(fixture), converse_stream.reducer(), keep)
  events()
  |> list.any(fn(e) {
    case e {
      types.Metered(..) -> True
      _ -> False
    }
  })
  |> should.be_true
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn model_stream_error_preserves_original_http_status_test() -> Nil {
  let bytes =
    frame(
      [
        #(":message-type", "exception"),
        #(":exception-type", "modelStreamErrorException"),
      ],
      <<"{\"originalStatusCode\":503}">>,
    )
  let fixture = start(200, content_type, [Headers, Send(bytes)])
  let assert Error(types.HttpError(503, _)) =
    converse_http.exchange(request(fixture), reducer(), fn(_) { types.Continue })
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn model_stream_error_without_http_status_is_a_provider_failure_test() -> Nil {
  let bytes =
    frame(
      [
        #(":message-type", "exception"),
        #(":exception-type", "modelStreamErrorException"),
      ],
      <<"{}">>,
    )
  let fixture = start(200, content_type, [Headers, Send(bytes)])
  let assert Error(types.ProviderError(_)) =
    converse_http.exchange(request(fixture), reducer(), fn(_) { types.Continue })
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn malformed_event_headers_json_and_utf8_are_protocol_failures_test() -> Nil {
  use bytes <- list.each([
    frame([#(":message-type", "event")], <<"{}">>),
    frame([#(":message-type", "unknown")], <<"{}">>),
    frame([#(":message-type", "event"), #(":event-type", "text")], <<255>>),
    event("text", "not JSON"),
  ])
  let fixture = start(200, content_type, [Headers, Send(bytes)])
  let assert Error(types.InvalidEvent(_)) =
    converse_http.exchange(request(fixture), reducer(), fn(_) { types.Continue })
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

@external(erlang, "erlang", "crc32")
fn crc32(bytes: BitArray) -> Int

pub fn frame_limit_is_always_at_most_eight_mebibytes_test() -> Nil {
  let prelude = <<8_388_609:size(32), 0:size(32)>>
  let bytes = <<prelude:bits, crc32(prelude):size(32)>>
  let fixture = start(200, content_type, [Headers, Send(bytes)])
  let exchange =
    openai_api.Exchange(..request(fixture), max_event_bytes: 16_777_216)
  converse_http.exchange(exchange, reducer(), fn(_) { types.Continue })
  |> should.equal(Error(types.EventTooLarge))
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn invalid_budget_cannot_panic_the_frame_decoder_test() -> Nil {
  let fixture = start(200, content_type, [])
  let exchange = openai_api.Exchange(..request(fixture), max_event_bytes: 1)
  let assert Error(types.InvalidRequest(_)) =
    converse_http.exchange(exchange, reducer(), fn(_) { types.Continue })
  stop(fixture)
}

/// Called in its own VM with ALBEDO_PROVIDER_TIMEOUT_MS=100 so it cannot
/// alter or race other tests' global provider budgets.
pub fn capped_budget_probe() -> Nil {
  let fixture = start(200, content_type, [Headers])
  let exchange =
    openai_api.Exchange(
      ..request(fixture),
      timeout_ms: 1000,
      first_event_timeout_ms: Some(2000),
    )
  converse_http.exchange(exchange, reducer(), fn(_) { types.Continue })
  |> should.equal(Error(types.Timeout(types.AwaitingFirstEvent, 100)))
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn synchronous_converse_decodes_bounded_json_and_metering_test() -> Nil {
  clear_events()
  let body =
    "{\"output\":{\"message\":{\"role\":\"assistant\",\"content\":[{\"text\":\"hello\"}]}},\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":1,\"outputTokens\":2,\"totalTokens\":3},\"metrics\":{\"latencyMs\":5}}"
  let fixture =
    start(200, "application/json", [
      Headers,
      Send(bit_array.from_string(body)),
      Finish,
    ])
  let assert Ok(result) =
    converse_http.exchange_sync(request(fixture), "test-model", keep)
  result.finish |> should.equal(types.Complete)
  result.tool_calls |> should.equal([])
  let assert Some(usage) = result.usage
  usage.input_tokens |> should.equal(1)
  usage.output_tokens |> should.equal(2)
  events()
  |> should.equal([types.Responded(200), types.Metered(usage, Some(3))])
  stop(fixture)
}

pub fn synchronous_converse_rejects_oversized_json_before_decode_test() -> Nil {
  let fixture =
    start(200, "application/json", [
      Headers,
      Send(bit_array.from_string(string.repeat("x", 1000))),
    ])
  let exchange = openai_api.Exchange(..request(fixture), max_event_bytes: 100)
  converse_http.exchange_sync(exchange, "test-model", fn(_) { types.Continue })
  |> should.equal(Error(types.EventTooLarge))
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn synchronous_converse_cancel_on_metering_discards_complete_turn_test() -> Nil {
  let body =
    "{\"output\":{\"message\":{\"role\":\"assistant\",\"content\":[{\"toolUse\":{\"toolUseId\":\"id\",\"name\":\"lookup\",\"input\":{}}}]}},\"stopReason\":\"tool_use\",\"usage\":{\"inputTokens\":1,\"outputTokens\":2,\"totalTokens\":3}}"
  let fixture =
    start(200, "application/json", [
      Headers,
      Send(bit_array.from_string(body)),
      Finish,
    ])
  converse_http.exchange_sync(request(fixture), "test-model", fn(e) {
    case e {
      types.Metered(..) -> types.Stop
      _ -> types.Continue
    }
  })
  |> should.equal(Error(types.Cancelled))
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn each_byte_http_chunk_fragment_is_reassembled_test() -> Nil {
  let actions = byte_chunks(complete())
  let fixture =
    start(200, content_type, [Headers, ..list.append(actions, [Finish])])
  converse_http.exchange(request(fixture), reducer(), fn(_) { types.Continue })
  |> should.equal(Ok(turn()))
  stop(fixture)
}

pub fn corrupt_message_crc_after_metadata_prevents_tool_publication_test() -> Nil {
  let good = event("text", "{}")
  let n = bit_array.byte_size(good) - 4
  let assert <<prefix:bytes-size(n), checksum:size(32)>> = good
  let checksum = checksum + 1
  let bad = <<prefix:bits, checksum:size(32)>>
  let fixture =
    start(200, content_type, [
      Headers,
      Send(complete()),
      Delay(10),
      Send(bad),
      Finish,
    ])
  let assert Error(types.InvalidEvent(reason)) =
    converse_http.exchange(request(fixture), reducer(), fn(_) { types.Continue })
  string.contains(reason, "CRC mismatch") |> should.be_true
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

fn byte_chunks(bytes: BitArray) -> List(Action) {
  case bytes {
    <<>> -> []
    <<byte, rest:bytes>> -> [Send(<<byte>>), ..byte_chunks(rest)]
    _ -> panic as "fixture contains a non-byte-aligned frame"
  }
}

/// The fixture closes its listener after the first connection. A second
/// exchange can succeed only by reusing the first clean response's socket.
pub fn a_clean_converse_response_preserves_connection_reuse_test() -> Nil {
  let fixture =
    start(200, content_type, [
      Headers,
      Send(complete()),
      Finish,
      ReceiveRequest,
      Headers,
      Send(complete()),
      Finish,
    ])
  converse_http.exchange(request(fixture), reducer(), fn(_) { types.Continue })
  |> should.equal(Ok(turn()))
  converse_http.exchange(request(fixture), reducer(), fn(_) { types.Continue })
  |> should.equal(Ok(turn()))
  stop(fixture)
}

/// TCP bytes arrive inside the budget, but the last header line does not.
/// An HTTP parser must not restart the first-event clock on each fragment.
pub fn slow_http_header_drips_cannot_extend_the_first_event_deadline_test() -> Nil {
  clear_events()
  let fixture =
    start(200, content_type, [
      Raw(<<"HTTP/1.1 200 fixture\r\n">>),
      Delay(70),
      Raw(<<"content-type: application/vnd.amazon.eventstream\r\n">>),
      Delay(70),
      Raw(<<"transfer-encoding: chunked\r\n">>),
      Delay(70),
      Raw(<<"\r\n">>),
      Send(complete()),
      Finish,
    ])
  let exchange =
    openai_api.Exchange(..request(fixture), first_event_timeout_ms: Some(200))
  let started = clock.monotonic_ms()
  converse_http.exchange(exchange, reducer(), keep)
  |> should.equal(Error(types.Timeout(types.AwaitingHeaders, 200)))
  let elapsed = clock.monotonic_ms() - started
  assert elapsed >= 150 && elapsed < 500
  events() |> should.equal([])
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

/// A chunk extension can drip without exposing any AWS frame to the pump.
/// Its partial chunk-size line must share the original absolute deadline.
pub fn slow_http_chunk_line_drips_cannot_extend_the_first_event_deadline_test() -> Nil {
  clear_events()
  let bytes = complete()
  let fixture =
    start(200, content_type, [
      Headers,
      Raw(bit_array.from_string(hex_size(bytes) <> ";fixture=")),
      Delay(150),
      Raw(<<"a">>),
      Delay(150),
      Raw(<<"b">>),
      Delay(150),
      Raw(<<"c">>),
      Delay(150),
      Raw(bit_array.concat([<<"\r\n">>, bytes, <<"\r\n">>])),
      Finish,
    ])
  let exchange =
    openai_api.Exchange(..request(fixture), first_event_timeout_ms: Some(500))
  let started = clock.monotonic_ms()
  converse_http.exchange(exchange, reducer(), keep)
  |> should.equal(Error(types.Timeout(types.AwaitingFirstEvent, 500)))
  let elapsed = clock.monotonic_ms() - started
  assert elapsed >= 450 && elapsed < 850
  events() |> should.equal([types.Responded(200)])
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

@external(erlang, "albedo_bedrock_converse_http_fixture", "hex_size")
fn hex_size(bytes: BitArray) -> String

/// A complete response may queue while a callback runs. Expiry still wins;
/// neither queued deltas nor tool proposals may be published afterwards.
pub fn expired_first_event_budget_rejects_an_already_queued_response_test() -> Nil {
  clear_events()
  let fixture = start(200, content_type, [Headers, Send(complete()), Finish])
  let exchange =
    openai_api.Exchange(..request(fixture), first_event_timeout_ms: Some(200))
  converse_http.exchange(exchange, reducer(), fn(e) {
    record(e)
    case e {
      types.Responded(_) -> clock.sleep(250)
      _ -> Nil
    }
    types.Continue
  })
  |> should.equal(Error(types.Timeout(types.AwaitingFirstEvent, 200)))
  events() |> should.equal([types.Responded(200)])
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

pub fn a_fast_response_keeps_the_first_event_deadline_and_connection_reuse_test() -> Nil {
  let fixture =
    start(200, content_type, [
      Headers,
      Send(complete()),
      Finish,
      ReceiveRequest,
      Headers,
      Send(complete()),
      Finish,
    ])
  let exchange =
    openai_api.Exchange(..request(fixture), first_event_timeout_ms: Some(500))
  converse_http.exchange(exchange, reducer(), fn(_) { types.Continue })
  |> should.equal(Ok(turn()))
  converse_http.exchange(exchange, reducer(), fn(_) { types.Continue })
  |> should.equal(Ok(turn()))
  stop(fixture)
}

fn sync_body() -> String {
  "{\"output\":{\"message\":{\"role\":\"assistant\",\"content\":[{\"text\":\"hello\"}]}},\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":1,\"outputTokens\":2,\"totalTokens\":3}}"
}

pub fn synchronous_converse_clean_eof_preserves_connection_reuse_test() -> Nil {
  let bytes = bit_array.from_string(sync_body())
  let fixture =
    start(200, "application/json", [
      Headers,
      Send(bytes),
      Finish,
      ReceiveRequest,
      Headers,
      Send(bytes),
      Finish,
    ])
  let exchange =
    openai_api.Exchange(..request(fixture), first_event_timeout_ms: Some(500))
  let assert Ok(first) =
    converse_http.exchange_sync(exchange, "test-model", fn(_) { types.Continue })
  first.finish |> should.equal(types.Complete)
  converse_http.exchange_sync(exchange, "test-model", fn(_) { types.Continue })
  |> should.equal(Ok(first))
  stop(fixture)
}

pub fn synchronous_converse_accepts_content_length_and_connection_close_eof_test() -> Nil {
  use framing <- list.each([
    "content-length: " <> string_size(sync_body()) <> "\r\n",
    "connection: close\r\n",
  ])
  let bytes =
    bit_array.from_string(
      "HTTP/1.1 200 fixture\r\ncontent-type: application/json\r\n"
      <> framing
      <> "\r\n"
      <> sync_body(),
    )
  let fixture = start(200, "application/json", [Raw(bytes), Disconnect])
  let assert Ok(result) =
    converse_http.exchange_sync(request(fixture), "test-model", fn(_) {
      types.Continue
    })
  result.finish |> should.equal(types.Complete)
  let assert Some(usage) = result.usage
  usage.input_tokens |> should.equal(1)
  usage.output_tokens |> should.equal(2)
  await_closed(fixture) |> should.be_true
  stop(fixture)
}

@external(erlang, "albedo_bedrock_converse_http_fixture", "string_size")
fn string_size(text: String) -> String

@external(erlang, "albedo_bedrock_converse_http_fixture", "raise_callback")
fn raise_callback() -> types.Control

@external(erlang, "albedo_bedrock_converse_http_fixture", "caught_callback")
fn caught_callback(run: fn() -> a) -> Bool

/// JSON decoding and metering happen after the final HTTP bytes. Even an
/// exception in that callback must discard the fully consumed socket.
pub fn raised_synchronous_metering_callback_closes_the_connection_after_eof_test() -> Nil {
  let fixture =
    start(200, "application/json", [
      Headers,
      Send(bit_array.from_string(sync_body())),
      Finish,
    ])
  caught_callback(fn() {
    converse_http.exchange_sync(request(fixture), "test-model", fn(e) {
      case e {
        types.Metered(..) -> raise_callback()
        _ -> types.Continue
      }
    })
  })
  |> should.be_true
  await_closed(fixture) |> should.be_true
  stop(fixture)
}
