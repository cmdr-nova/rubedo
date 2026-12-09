//// The Converse reducer over generated replies: text, signed and redacted
//// reasoning, typed and untyped tool calls cut anywhere, unknown complete
//// blocks, every documented stop reason and cached usage. The defects: a
//// block's content lost, merged or reordered; a call given another id, index
//// or arguments; usage miscounted; native blocks that do not replay
//// byte-for-byte to the same model; the non-streaming response reading
//// differently from the stream; and a stream that is cut, fails, or breaks
//// one rule of the protocol yielding a turn, so its tool calls would run.
//// The reducer is pure, so this is the cheapest tier that sees them.

import albedo_ext_bedrock/converse_events.{type Reply, Reply}
import albedo_ext_bedrock/converse_stream
import albedo_ext_bedrock/converse_wire
import albedo_model as types
import albedo_property
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/string_tree
import qcheck

/// A complete stream reads back as the reply, and so does the non-streaming
/// response with the same content; both replay their native blocks unchanged.
pub fn a_converse_reply_reads_back_and_replays_its_native_blocks_test_() -> albedo_property.Timed {
  use <- albedo_property.within(600)
  use reply <- albedo_property.run(300, converse_events.reply())
  let #(fed, turn) = read(converse_events.events(reply))
  let assert Ok(turn) = turn as "a complete stream failed"
  assert fed == converse_events.expected_events(reply)
  check_turn(reply, turn)
  let assert Ok(whole) =
    converse_stream.decode_response_for_model(
      converse_events.model,
      converse_events.response(reply),
    )
    as "a complete response failed"
  check_turn(reply, whole)
}

fn check_turn(reply: Reply, turn: types.Turn) -> Nil {
  let calls = converse_events.expected_calls(reply)
  assert list.map(turn.tool_calls, fn(call) { #(call.id, call.name) })
    == list.map(calls, fn(call) { #(call.0, call.1) })
  assert list.map(turn.tool_calls, fn(call) { parse(call.arguments) })
    == list.map(calls, fn(call) { parse(call.2) })
  assert turn.call_indices == list.map(calls, fn(call) { #(call.0, call.3) })
  assert turn.finish == converse_events.finish_of(reply.stop)
  assert turn.usage == Some(converse_events.expected_usage(reply))
  let assert [item] = turn.output
  assert types.inspect_item(
      item,
      decode.at(["content"], decode.optional(decode.string)),
    )
    |> result.map(option.unwrap(_, ""))
    == Ok(converse_events.expected_text(reply))
  assert replayed(item, converse_events.model)
    == Ok(values(converse_events.native_blocks(reply)))
}

/// The assistant blocks a request to `model` sends for this item, after the
/// item went through the durable transcript's JSON.
fn replayed(
  item: types.ReplayItem,
  model: String,
) -> Result(List(Dynamic), types.Error) {
  let assert Ok(restored) =
    json.parse(
      json.to_string(types.replay_json(item)),
      types.replay_decoder(types.ChatCompletions),
    )
  let request =
    types.Request(
      model,
      None,
      [types.User("go"), types.Replay(restored)],
      [],
      Some(100),
      types.defaults,
    )
  use tree <- result.map(converse_wire.encode_body(request))
  let assert Ok(messages) =
    json.parse(
      string_tree.to_string(tree),
      decode.field("messages", decode.list(decode.dynamic), decode.success),
    )
  case messages {
    [_, assistant] -> {
      let assert Ok(content) =
        decode.run(
          assistant,
          decode.field("content", decode.list(decode.dynamic), decode.success),
        )
      content
    }
    _ -> []
  }
}

/// Every strict prefix of a complete stream ends unexpectedly, and an
/// exception after any event fails it with the exception's refusal.
pub fn a_cut_or_failed_converse_stream_yields_no_turn_test_() -> albedo_property.Timed {
  use <- albedo_property.within(600)
  use #(reply, cut, fail) <- albedo_property.run(
    300,
    qcheck.tuple3(
      converse_events.reply(),
      qcheck.small_non_negative_int(),
      qcheck.bool(),
    ),
  )
  let events = converse_events.events(reply)
  let kept = list.take(events, cut % list.length(events))
  case fail {
    True -> {
      let #(_, result) =
        read(
          list.append(kept, [
            "{\"throttlingException\":{\"message\":\"slow down\"}}",
          ]),
        )
      let assert Error(types.Refused(types.RateLimited(_), _, _)) = result
        as "a failed stream settled as a turn"
      Nil
    }
    False -> {
      let #(_, result) = read(kept)
      assert result == Error(types.UnexpectedEnd)
        as "a cut stream settled as a turn"
    }
  }
}

/// fix(bedrock): a tool that takes no arguments may stream no input delta at
/// all. Its call carries an empty object instead of failing the turn.
pub fn a_tool_call_without_input_deltas_has_empty_object_arguments_test() -> Nil {
  let reply =
    Reply(
      [converse_events.Tool("now", [], False, False)],
      "tool_use",
      1,
      2,
      None,
      None,
    )
  let #(_, turn) = read(converse_events.events(reply))
  let assert Ok(turn) = turn
  assert turn.tool_calls == [types.ToolCall("tool-0", "now", "{}")]
}

// ---- one rule broken ----------------------------------------------------------

type Expect {
  Invalid
  Refused(String)
  Ended
}

/// A valid reply with one protocol rule broken fails with the error its rule
/// names, and never yields a turn.
pub fn a_converse_stream_breaking_one_rule_yields_no_turn_test_() -> albedo_property.Timed {
  use <- albedo_property.within(600)
  use #(reply, fault, at) <- albedo_property.run(
    600,
    qcheck.tuple3(
      converse_events.reply(),
      qcheck.bounded_int(0, list.length(faults) - 1),
      qcheck.small_non_negative_int(),
    ),
  )
  let assert Ok(name) = list.drop(faults, fault) |> list.first
  let #(events, expect) = break(reply, name, at)
  let #(_, result) = read(events)
  case expect, result {
    Invalid, Error(types.InvalidEvent(_)) -> Nil
    Ended, Error(types.UnexpectedEnd) -> Nil
    Refused(""), Error(types.Unsupported(_)) -> Nil
    Refused(message), Error(types.Unsupported(actual)) if message == actual ->
      Nil
    _, _ ->
      panic as {
        "fault "
        <> name
        <> " expected "
        <> string.inspect(expect)
        <> " got "
        <> string.inspect(result)
      }
  }
}

const faults = [
  "drop metadata", "drop stop", "repeat metadata", "repeat start", "no start",
  "user role", "unknown event", "content after stop", "delta after block stop",
  "open block at stop", "negative index", "bad usage", "wrong stop",
  "malformed arguments", "duplicate tool id", "input in tool start", "tool type",
  "empty tool identity", "unknown delta", "mixed delta union",
  "tool delta field", "tool delta without start", "kind change",
  "mixed reasoning", "reasoningText delta", "conflicting vendor", "bad redacted",
  "bad signature", "repeat block start", "stop missing block",
  "repeat block stop",
]

fn break(reply: Reply, fault: String, at: Int) -> #(List(String), Expect) {
  let frames = converse_events.frames(reply)
  let blocks = list.length(reply.blocks)
  let calls = converse_events.expected_calls(reply) != []
  let body = list.take(frames, list.length(frames) - 2)
  let stop = converse_events.stop(reply.stop)
  let metadata = converse_events.metadata(reply)
  // A bad block appended after the reply's own, then the usual ending.
  let with = fn(extra: List(#(String, String)), stop: String) {
    list.flatten([body, extra, [converse_events.stop(stop), metadata]])
    |> list.map(converse_events.envelope)
  }
  let n = blocks
  case fault {
    "drop metadata" -> #(
      list.map(list.append(body, [stop]), converse_events.envelope),
      Ended,
    )
    "drop stop" -> #(
      list.map(list.append(body, [metadata]), converse_events.envelope),
      Invalid,
    )
    "repeat metadata" -> #(
      list.map(list.append(frames, [metadata]), converse_events.envelope),
      Invalid,
    )
    "repeat start" -> #(
      insert(
        list.map(frames, converse_events.envelope),
        1 + at % list.length(frames),
        "{\"messageStart\":{\"role\":\"assistant\"}}",
      ),
      Invalid,
    )
    "no start" -> #(
      list.drop(list.map(frames, converse_events.envelope), 1),
      Invalid,
    )
    "user role" -> #(
      [
        "{\"messageStart\":{\"role\":\"user\"}}",
        ..list.drop(list.map(frames, converse_events.envelope), 1)
      ],
      Invalid,
    )
    "unknown event" -> #(
      insert(
        list.map(frames, converse_events.envelope),
        1 + at % list.length(frames),
        "{\"futureEvent\":{}}",
      ),
      Refused(""),
    )
    "content after stop" -> #(
      list.flatten([body, [stop, text(n, "late"), metadata]])
        |> list.map(converse_events.envelope),
      Invalid,
    )
    "delta after block stop" -> #(
      with([text(n, "a"), close(n), text(n, "b"), close(n)], reply.stop),
      Invalid,
    )
    "open block at stop" -> #(with([text(n, "a")], reply.stop), Invalid)
    "negative index" -> #(with([text(-1, "a"), close(-1)], reply.stop), Invalid)
    "bad usage" -> #(
      list.flatten([
        body,
        [
          stop,
          #(
            "metadata",
            "{\"usage\":"
              <> pick_fault(at, [
              "{\"inputTokens\":1,\"outputTokens\":2,\"cacheReadInputTokens\":-1}",
              "{\"inputTokens\":1,\"outputTokens\":2,\"cacheWriteInputTokens\":-1}",
              "{\"inputTokens\":-1,\"outputTokens\":2}",
              "{\"inputTokens\":1,\"outputTokens\":2,\"totalTokens\":-3}",
              "{\"inputTokens\":1,\"outputTokens\":2,\"totalTokens\":\"bad\"}",
              "{\"inputTokens\":1}",
            ])
              <> "}",
          ),
        ],
      ])
        |> list.map(converse_events.envelope),
      Invalid,
    )
    "wrong stop" -> #(with([], wrong_stop_reason(calls, at)), Invalid)
    "malformed arguments" -> #(
      with(
        tool_frames(n, tool_identity("bad"), [
          pick_fault(at, ["{broken", "[]", "\"s\"", "1", "null", "{}x"]),
        ]),
        "tool_use",
      ),
      Invalid,
    )
    "duplicate tool id" -> #(
      with(
        list.append(
          tool_frames(n, tool_identity("dup"), ["{}"]),
          tool_frames(n + 1, tool_identity("dup"), ["{}"]),
        ),
        "tool_use",
      ),
      Invalid,
    )
    "input in tool start" -> #(
      with(
        tool_frames(
          n,
          tool_identity("id")
            <> ",\"input\":"
            <> pick_fault(at, ["{\"code\":\"wrong\"}", "null", "\"wrong\""]),
          ["{\"code\":\"right\"}"],
        ),
        "tool_use",
      ),
      Invalid,
    )
    "tool type" -> {
      // Rejected types are named by fixed labels only, never the provider's
      // own value.
      let #(value, label) =
        pick_fault(at, [
          #("\"server_tool_use\"", "server_tool_use"),
          #("\"SECRET_RESPONSE_SENTINEL\"", "unknown string (redacted)"),
          #("\"\"", "unknown string (redacted)"),
          #("null", "malformed value (redacted)"),
          #("3", "malformed value (redacted)"),
          #("{\"secret\":\"SECRET\"}", "malformed value (redacted)"),
        ])
      #(
        with(
          tool_frames(n, tool_identity("id") <> ",\"type\":" <> value, ["{}"]),
          "tool_use",
        ),
        Refused("Converse toolUse.type is not supported: " <> label),
      )
    }
    "empty tool identity" -> #(
      with(
        tool_frames(
          n,
          pick_fault(at, [
            "\"toolUseId\":\"\",\"name\":\"python\"",
            "\"toolUseId\":\"id\",\"name\":\"\"",
            "\"name\":\"python\"",
          ]),
          ["{}"],
        ),
        "tool_use",
      ),
      Invalid,
    )
    "unknown delta" -> #(
      with(
        [delta(n, "{\"futureOpaque\":{\"fragment\":\"x\"}}"), close(n)],
        reply.stop,
      ),
      Refused(""),
    )
    "mixed delta union" -> #(
      with(
        [
          delta(n, "{\"text\":\"x\",\"toolUse\":{\"input\":\"{}\"}}"),
          close(n),
        ],
        reply.stop,
      ),
      Invalid,
    )
    "tool delta field" -> #(
      with(
        [
          start(n, "{\"toolUse\":{" <> tool_identity("id") <> "}}"),
          delta(n, "{\"toolUse\":{\"input\":\"{}\",\"extra\":1}}"),
          close(n),
        ],
        "tool_use",
      ),
      Refused(""),
    )
    "tool delta without start" -> #(
      with([delta(n, "{\"toolUse\":{\"input\":\"{}\"}}"), close(n)], "tool_use"),
      Invalid,
    )
    "kind change" -> #(
      with(
        pick_fault(at, [
          [
            start(n, "{\"toolUse\":{" <> tool_identity("id") <> "}}"),
            text(n, "x"),
            close(n),
          ],
          [text(n, "x"), reasoning_frame(n, ["\"text\":\"hmm\""]), close(n)],
          [reasoning_frame(n, ["\"text\":\"hmm\""]), text(n, "x"), close(n)],
        ]),
        "tool_use",
      ),
      Invalid,
    )
    "mixed reasoning" -> {
      let text = "\"text\":\"hmm\""
      let empty = "\"text\":\"\""
      let signature = "\"signature\":\"signed\""
      let redacted = "\"redactedContent\":\"AQI=\""
      #(
        with(
          list.append(
            pick_fault(at, [
              [reasoning_frame(n, [text, redacted])],
              [reasoning_frame(n, [text]), reasoning_frame(n, [redacted])],
              [reasoning_frame(n, [redacted]), reasoning_frame(n, [text])],
              [reasoning_frame(n, [empty]), reasoning_frame(n, [redacted])],
              [reasoning_frame(n, [signature]), reasoning_frame(n, [redacted])],
              [reasoning_frame(n, [redacted]), reasoning_frame(n, [signature])],
              [reasoning_frame(n, [signature, redacted])],
              [reasoning_frame(n, [text, signature])],
            ]),
            [close(n)],
          ),
          reply.stop,
        ),
        Invalid,
      )
    }
    "reasoningText delta" -> {
      let reserved =
        "\"reasoningText\":{\"text\":\"opaque\",\"signature\":\"s\",\"future\":\"keep\"}"
      #(
        with(
          list.append(
            pick_fault(at, [
              [reasoning_frame(n, [reserved])],
              [reasoning_frame(n, [reserved, "\"text\":\"hmm\""])],
              [
                reasoning_frame(n, ["\"text\":\"hmm\""]),
                reasoning_frame(n, [reserved]),
              ],
              [
                reasoning_frame(n, [reserved]),
                reasoning_frame(n, ["\"signature\":\"s\""]),
              ],
              [reasoning_frame(n, [reserved, "\"redactedContent\":\"AQI=\""])],
            ]),
            [close(n)],
          ),
          reply.stop,
        ),
        Refused(""),
      )
    }
    "conflicting vendor" -> #(
      with(
        [
          reasoning_frame(n, ["\"text\":\"hmm\"", "\"vendor\":{\"v\":3}"]),
          reasoning_frame(n, ["\"vendor\":{\"v\":4}"]),
          close(n),
        ],
        reply.stop,
      ),
      Refused(""),
    )
    "bad redacted" -> #(
      with(
        [
          reasoning_frame(n, [
            "\"redactedContent\":"
            <> pick_fault(at, ["\"not-base64!\"", "null", "3"]),
          ]),
          close(n),
        ],
        reply.stop,
      ),
      Invalid,
    )
    "bad signature" -> #(
      with(
        [
          reasoning_frame(n, ["\"text\":\"hmm\""]),
          reasoning_frame(n, [
            "\"signature\":" <> pick_fault(at, ["null", "3", "{}"]),
          ]),
          close(n),
        ],
        reply.stop,
      ),
      Invalid,
    )
    "repeat block start" -> #(
      with(
        [
          start(n, "{\"futureOpaque\":{}}"),
          start(n, "{\"futureOpaque\":{}}"),
          close(n),
        ],
        reply.stop,
      ),
      Invalid,
    )
    "stop missing block" -> #(with([close(n)], reply.stop), Invalid)
    "repeat block stop" -> #(
      with([text(n, "a"), close(n), close(n)], reply.stop),
      Invalid,
    )
    _ -> panic as { "unknown fault " <> fault }
  }
}

fn tool_frames(
  index: Int,
  fields: String,
  input: List(String),
) -> List(#(String, String)) {
  list.flatten([
    [start(index, "{\"toolUse\":{" <> fields <> "}}")],
    list.map(input, fn(part) {
      delta(
        index,
        "{\"toolUse\":{\"input\":" <> json.to_string(json.string(part)) <> "}}",
      )
    }),
    [close(index)],
  ])
}

fn pick_fault(at: Int, options: List(a)) -> a {
  let assert Ok(chosen) =
    list.drop(options, at % list.length(options)) |> list.first
  chosen
}

fn wrong_stop_reason(calls: Bool, at: Int) -> String {
  case calls {
    True -> pick_fault(at, ["end_turn", "max_tokens"])
    False -> "tool_use"
  }
}

fn tool_identity(id: String) -> String {
  "\"toolUseId\":\"" <> id <> "\",\"name\":\"python\""
}

fn reasoning_frame(n: Int, fields: List(String)) -> #(String, String) {
  delta(n, "{\"reasoningContent\":{" <> string.join(fields, ",") <> "}}")
}

fn insert(events: List(String), at: Int, event: String) -> List(String) {
  list.flatten([list.take(events, at), [event], list.drop(events, at)])
}

fn start(index: Int, start: String) -> #(String, String) {
  #(
    "contentBlockStart",
    "{\"contentBlockIndex\":"
      <> int.to_string(index)
      <> ",\"start\":"
      <> start
      <> "}",
  )
}

fn delta(index: Int, delta: String) -> #(String, String) {
  #(
    "contentBlockDelta",
    "{\"contentBlockIndex\":"
      <> int.to_string(index)
      <> ",\"delta\":"
      <> delta
      <> "}",
  )
}

fn text(index: Int, text: String) -> #(String, String) {
  delta(index, "{\"text\":" <> json.to_string(json.string(text)) <> "}")
}

fn close(index: Int) -> #(String, String) {
  #(
    "contentBlockStop",
    "{\"contentBlockIndex\":" <> int.to_string(index) <> "}",
  )
}

// ---- unconstrained input ------------------------------------------------------

/// Any event with bytes removed or replaced, after any valid prefix, is
/// read or refused without crashing the reducer.
pub fn damaged_converse_events_never_crash_the_reducer_test_() -> albedo_property.Timed {
  use <- albedo_property.within(600)
  use #(reply, at, #(from, length), replacement) <- albedo_property.run(
    300,
    qcheck.tuple4(
      converse_events.reply(),
      qcheck.small_non_negative_int(),
      qcheck.tuple2(qcheck.small_non_negative_int(), qcheck.bounded_int(0, 8)),
      converse_events.one_of(["", "\"", "{", "}", "-1", "null", "é", "[]", ":"]),
    ),
  )
  let events = converse_events.events(reply)
  let at = at % list.length(events)
  let assert Ok(event) = list.drop(events, at) |> list.first
  let from = from % { string.length(event) + 1 }
  let damaged =
    string.slice(event, 0, from)
    <> replacement
    <> string.drop_start(event, from + length)
  let #(_, _) =
    read(
      list.flatten([list.take(events, at), [damaged], list.drop(events, at + 1)]),
    )
  Nil
}

// ---- refusals -------------------------------------------------------------------

/// AWS names its failures; each name has one refusal, which decides retry
/// and rotation. The table is AWS's ConverseStream error list.
pub fn aws_exception_names_map_to_their_refusals_test() -> Nil {
  let limited = types.RateLimited(types.RateLimit(None, None, None))
  use #(name, status, expected) <- list.each([
    #("throttlingException", None, limited),
    #("ThrottlingException", None, limited),
    #("TooManyRequestsException", None, limited),
    #("serviceUnavailableException", None, types.Unavailable),
    #("modelTimeoutException", None, types.Unavailable),
    // fix(bedrock) cd9defd3f: a model still loading is retried, like a 503,
    // not read as a rate limit the loop never retries.
    #("modelNotReadyException", None, types.Unavailable),
    #("internalServerException", None, types.Failed),
    #("InternalFailure", None, types.Failed),
    #("validationException", None, types.Rejected),
    #("accessDeniedException", None, types.AccountBlocked(types.NotEntitled)),
    #("resourceNotFoundException", None, types.ModelUnavailable),
    #("modelStreamErrorException", Some(503), types.Unavailable),
    #("modelStreamErrorException", Some(429), limited),
    #("modelStreamErrorException", Some(400), types.Rejected),
    #("modelStreamErrorException", None, types.Failed),
    #("newFailure", Some(429), types.Failed),
  ])
  assert converse_stream.exception(name, status) == expected
    as { name <> " " <> string.inspect(status) }
}

/// Only an HTTP error status in `originalStatusCode` counts as one.
pub fn a_model_stream_error_names_only_an_http_error_status_test() -> Nil {
  use #(payload, expected) <- list.each([
    #("{\"originalStatusCode\":503}", Some(503)),
    #("{\"originalStatusCode\":400}", Some(400)),
    #("{\"originalStatusCode\":599}", Some(599)),
    #("{\"originalStatusCode\":399}", None),
    #("{\"originalStatusCode\":600}", None),
    #("{\"originalStatusCode\":\"503\"}", None),
    #("{}", None),
  ])
  let assert Ok(value) = json.parse(payload, decode.dynamic)
  assert converse_stream.payload_status(value) == expected as payload
}

// ---- helpers --------------------------------------------------------------------

/// Feed the events in order, collecting callbacks. A feed that settles a turn
/// early is itself a failure: Converse settles only at the end.
fn read(
  events: List(String),
) -> #(List(types.Event), Result(types.Turn, types.Error)) {
  let reducer = converse_stream.reducer_for_model(converse_events.model)
  let outcome =
    list.try_fold(events, #(reducer, []), fn(state, event) {
      let #(reducer, seen) = state
      use #(next, events, turn) <- result.map(reducer.feed(event))
      assert turn == None as "a feed settled a Converse turn before its end"
      #(next, list.append(seen, events))
    })
  case outcome {
    Error(error) -> #([], Error(error))
    Ok(#(reducer, seen)) -> #(seen, reducer.finish())
  }
}

fn parse(text: String) -> Result(Dynamic, json.DecodeError) {
  json.parse(text, decode.dynamic)
}

fn values(blocks: List(Json)) -> List(Dynamic) {
  let assert Ok(values) =
    json.parse(
      json.to_string(json.preprocessed_array(blocks)),
      decode.list(decode.dynamic),
    )
  values
}
