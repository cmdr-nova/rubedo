//// Bedrock Converse streams, generated from text and tool blocks and read
//// back through the reducer. Converse sends `messageStop` before `metadata`,
//// and only both complete a turn. The defects: text or tool input lost or
//// merged across deltas and blocks, a call given another id or index, usage
//// dropped, and a stream that stopped early, or failed after any event,
//// yielding a turn with calls to execute.

import albedo_ext_bedrock/converse_stream
import albedo_model as types
import albedo_model_stream.{type Reducer}
import albedo_property
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import qcheck.{type Generator}

type Block {
  Text(chunks: List(String))
  Tool(name: String, input: List(String))
}

type Reply {
  Reply(blocks: List(Block), input_tokens: Int, output_tokens: Int)
}

pub fn a_converse_stream_reads_back_the_blocks_it_encodes_test_() -> albedo_property.Timed {
  use <- albedo_property.within(3600)
  use reply <- albedo_property.run(300, reply())
  let assert Ok(turn) = read(encode(reply)) as "a complete stream failed"
  let indexed =
    list.index_map(reply.blocks, fn(block, index) { #(index, block) })
  let calls =
    list.filter_map(indexed, fn(entry) {
      case entry.1 {
        Tool(name, input) -> Ok(#(entry.0, name, arguments(input)))
        Text(_) -> Error(Nil)
      }
    })
  assert list.map(turn.tool_calls, fn(call) { #(call.name, call.arguments) })
    == list.map(calls, fn(call) { #(call.1, call.2) })
  assert list.map(turn.call_indices, fn(pair) { pair.1 })
    == list.map(calls, fn(call) { call.0 })
  assert list.map(turn.tool_calls, fn(call) { call.id })
    == list.map(calls, fn(call) { "tool-" <> int.to_string(call.0) })
  assert turn.finish
    == case calls {
      [] -> types.Complete
      _ -> types.ToolCalls
    }
  assert option.map(turn.usage, fn(usage) {
      #(usage.input_tokens, usage.output_tokens)
    })
    == Some(#(reply.input_tokens, reply.output_tokens))
  let text =
    list.filter_map(reply.blocks, fn(block) {
      case block {
        Text(chunks) -> Ok(string.concat(chunks))
        Tool(..) -> Error(Nil)
      }
    })
    |> string.concat
  let assert [item] = turn.output
  assert types.inspect_item(
      item,
      decode.at(["content"], decode.optional(decode.string)),
    )
    |> result.map(option.unwrap(_, ""))
    == Ok(text)
}

/// Every strict prefix of a complete stream ends unexpectedly, and an
/// exception after any event fails it.
pub fn a_cut_or_failed_converse_stream_yields_no_turn_test_() -> albedo_property.Timed {
  use <- albedo_property.within(3600)
  use #(reply, cut, fail) <- albedo_property.run(
    300,
    qcheck.tuple3(reply(), qcheck.small_non_negative_int(), qcheck.bool()),
  )
  let events = encode(reply)
  let kept = list.take(events, cut % list.length(events))
  let events = case fail {
    True ->
      list.append(kept, [
        "{\"modelStreamErrorException\":{\"message\":\"failed\"}}",
      ])
    False -> kept
  }
  let assert Error(_) = read(events)
    as "a cut or failed stream settled as a turn"
  Nil
}

fn read(events: List(String)) -> Result(types.Turn, types.Error) {
  let started: Result(Reducer, types.Error) = Ok(converse_stream.reducer())
  list.fold(events, #(started, None), fn(state, event) {
    case state {
      #(Ok(reducer), None) ->
        case reducer.feed(event) {
          Error(error) -> #(Error(error), None)
          Ok(#(next, _, turn)) -> #(Ok(next), turn)
        }
      _ -> state
    }
  })
  |> fn(state) {
    case state {
      #(_, Some(turn)) -> Ok(turn)
      #(Error(error), None) -> Error(error)
      #(Ok(reducer), None) -> reducer.finish()
    }
  }
}

// ---- the reference encoder --------------------------------------------------

fn encode(reply: Reply) -> List(String) {
  let indexed =
    list.index_map(reply.blocks, fn(block, index) { #(index, block) })
  let calls =
    list.any(reply.blocks, fn(block) {
      case block {
        Tool(..) -> True
        Text(_) -> False
      }
    })
  list.flatten([
    [event("messageStart", [#("role", json.string("assistant"))])],
    list.flat_map(indexed, fn(entry) { block(entry.0, entry.1) }),
    [
      event("messageStop", [
        #(
          "stopReason",
          json.string(case calls {
            True -> "tool_use"
            False -> "end_turn"
          }),
        ),
      ]),
      event("metadata", [
        #(
          "usage",
          json.object([
            #("inputTokens", json.int(reply.input_tokens)),
            #("outputTokens", json.int(reply.output_tokens)),
            #("totalTokens", json.int(reply.input_tokens + reply.output_tokens)),
          ]),
        ),
      ]),
    ],
  ])
}

fn block(index: Int, block: Block) -> List(String) {
  let at = #("contentBlockIndex", json.int(index))
  let delta = fn(value: Json) {
    event("contentBlockDelta", [at, #("delta", value)])
  }
  let start = case block {
    Tool(name, _) -> [
      event("contentBlockStart", [
        at,
        #(
          "start",
          json.object([
            #(
              "toolUse",
              json.object([
                #("toolUseId", json.string("tool-" <> int.to_string(index))),
                #("name", json.string(name)),
              ]),
            ),
          ]),
        ),
      ]),
    ]
    Text(_) -> []
  }
  let deltas = case block {
    Text(chunks) ->
      list.map(chunks, fn(text) {
        delta(json.object([#("text", json.string(text))]))
      })
    Tool(_, input) ->
      list.map(input, fn(part) {
        delta(
          json.object([
            #("toolUse", json.object([#("input", json.string(part))])),
          ]),
        )
      })
  }
  list.flatten([start, deltas, [event("contentBlockStop", [at])]])
}

fn event(name: String, fields: List(#(String, Json))) -> String {
  json.to_string(json.object([#(name, json.object(fields))]))
}

fn arguments(input: List(String)) -> String {
  case string.concat(input) {
    "" -> "{}"
    text -> text
  }
}

// ---- generators -------------------------------------------------------------

fn reply() -> Generator(Reply) {
  qcheck.map3(
    qcheck.generic_list(
      qcheck.from_generators(
        qcheck.map(qcheck.generic_list(text(), qcheck.bounded_int(1, 3)), Text),
        [qcheck.map2(one_of(["lookup", "python"]), input(), Tool)],
      ),
      qcheck.bounded_int(0, 4),
    ),
    qcheck.bounded_int(0, 500),
    qcheck.bounded_int(0, 500),
    Reply,
  )
}

fn input() -> Generator(List(String)) {
  use value <- qcheck.bind(
    one_of(["{\"id\":\"a\"}", "{\"code\":\"print('é')\"}", "{\"a\":[1,2]}"]),
  )
  use cuts <- qcheck.map(qcheck.generic_list(
    qcheck.bounded_int(1, 5),
    qcheck.bounded_int(0, 3),
  ))
  split(value, cuts)
}

fn split(text: String, cuts: List(Int)) -> List(String) {
  case cuts, text {
    _, "" -> []
    [], _ -> [text]
    [size, ..rest], _ -> [
      string.slice(text, 0, size),
      ..split(string.drop_start(text, size), rest)
    ]
  }
}

fn text() -> Generator(String) {
  one_of(["a", " ", "é", "日本", "🚀x"])
}

fn one_of(values: List(String)) -> Generator(String) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}
