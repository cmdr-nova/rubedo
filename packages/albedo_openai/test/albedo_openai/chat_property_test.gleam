//// Chat Completions streams, generated from a turn and read back through the
//// SSE parser and the chat reducer. The defects: text, reasoning, or tool
//// arguments lost, doubled, or reordered at a chunk or UTF-8 boundary; a
//// trailing usage chunk dropped; a repeated finish committing the answer
//// twice; and a stream that broke off, or sent data after its finish, still
//// yielding a turn with calls to execute. The encoder below writes the wire
//// shapes from the Chat Completions reference and the gateways named in
//// provider-requests.md, independently of the reducer.

import albedo_model as types
import albedo_openai/request
import albedo_openai/stream
import albedo_property
import albedo_sse as sse
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck.{type Generator}

type Call {
  Call(id: String, name: String, arguments: List(String))
}

type Turn {
  Turn(
    texts: List(String),
    reasoning_field: String,
    reasoning: List(String),
    calls: List(Call),
    finish: String,
    usage: Option(#(Int, Int)),
    trailers: Int,
  )
}

type Read {
  Read(
    turn: Option(types.Turn),
    text: String,
    thinking: String,
    error: Option(types.Error),
  )
}

pub fn a_chat_stream_reads_back_the_turn_it_encodes_at_any_chunking_test_() -> #(
  Atom,
  Int,
  fn() -> Nil,
) {
  timeout(fn() {
    use #(turn, cuts) <- albedo_property.run(300, qcheck.tuple2(turn(), cuts()))
    let read = read(encode(turn), cuts)
    let assert None = read.error as "a valid stream failed"
    let assert Some(got) = read.turn as "a valid stream yielded no turn"
    let content = string.concat(turn.texts)
    let thought = string.concat(turn.reasoning)
    assert read.text == content
    assert read.thinking == thought
    assert got.finish == finish(turn.finish)
    assert list.map(got.tool_calls, fn(call) {
        #(call.id, call.name, call.arguments)
      })
      == case turn.finish {
        "tool_calls" ->
          list.map(turn.calls, fn(call) {
            #(call.id, call.name, string.concat(call.arguments))
          })
        _ -> []
      }
    assert option.map(got.usage, fn(usage) {
        #(usage.input_tokens, usage.output_tokens)
      })
      == turn.usage
    let assert [item] = got.output
    let message = types.replay_value(item)
    assert decode.run(
        message,
        decode.at(["content"], decode.optional(decode.string)),
      )
      == Ok(case content {
        "" -> None
        _ -> Some(content)
      })
    let reasoned =
      decode.run(message, decode.at([turn.reasoning_field], decode.string))
      |> option.from_result
    assert reasoned
      == case thought {
        "" -> None
        _ -> Some(thought)
      }
  })
}

/// A stream cut short, or one that keeps talking after its finish, fails and
/// never yields calls to execute, whatever was streamed before.
pub fn a_broken_chat_stream_never_yields_executable_calls_test_() -> #(
  Atom,
  Int,
  fn() -> Nil,
) {
  timeout(fn() {
    use #(turn, mutation, cuts) <- albedo_property.run(
      300,
      qcheck.tuple3(turn(), qcheck.bounded_int(0, 4), cuts()),
    )
    let frames = encode(turn)
    let broken = case mutation {
      // [DONE] before any finish reason.
      0 -> list.append(before_finish(turn), ["[DONE]"])
      // No [DONE].
      1 -> list.take(frames, list.length(frames) - 1)
      // A late choice with content after the finish.
      2 -> late(frames, delta([#("content", json.string("late"))]), turn.finish)
      // A later chunk with another finish reason.
      3 -> late(frames, delta([]), "content_filter")
      // A late tool call fragment.
      _ ->
        late(
          frames,
          delta([
            #(
              "tool_calls",
              json.preprocessed_array([
                json.object([
                  #("index", json.int(7)),
                  #("id", json.string("late")),
                  #(
                    "function",
                    json.object([
                      #("name", json.string("python")),
                      #("arguments", json.string("{}")),
                    ]),
                  ),
                ]),
              ]),
            ),
          ]),
          turn.finish,
        )
    }
    let read = read(broken, cuts)
    assert read.turn == None as "a broken stream yielded a turn"
    case mutation {
      1 -> Nil
      _ -> {
        let assert Some(_) = read.error as "a broken stream did not fail"
        Nil
      }
    }
  })
}

/// DeepSeek's thinking mode refuses a request whose assistant messages lack
/// `reasoning_content` once any has it. Each assistant message then carries
/// the field, its own value kept; without one in the history none gains it.
pub fn assistant_messages_echo_reasoning_once_the_history_has_it_test() -> Nil {
  use history <- albedo_property.run(300, history())
  let assert Ok(messages) = request.inputs(types.ChatCompletions, history)
  let speaks =
    list.any(history, fn(input) {
      case input {
        types.Replay(item) -> types.replay_has(item, "reasoning_content")
        _ -> False
      }
    })
  assert list.length(messages) == list.length(history)
  list.zip(history, messages)
  |> list.each(fn(pair) {
    let #(input, message) = pair
    let message = json.to_string(message)
    let role = json.parse(message, decode.at(["role"], decode.string))
    let reasoning =
      json.parse(message, decode.at(["reasoning_content"], decode.string))
      |> option.from_result
    let expected = case role, input {
      Ok("assistant"), types.Replay(item) ->
        case
          types.inspect_item(
            item,
            decode.at(["reasoning_content"], decode.string),
          )
        {
          Ok(own) -> Some(own)
          Error(_) if speaks -> Some("")
          Error(_) -> None
        }
      Ok("assistant"), _ if speaks -> Some("")
      _, _ -> None
    }
    assert reasoning == expected
  })
}

fn history() -> Generator(List(types.Input)) {
  qcheck.generic_list(
    qcheck.from_generators(qcheck.map(text(), types.User), [
      qcheck.map(text(), types.Assistant),
      qcheck.map(text(), fn(text) { types.ToolOutput("call_0", text, []) }),
      qcheck.map2(text(), qcheck.option_from(text()), fn(text, reasoning) {
        let fields = [
          #("role", json.string("assistant")),
          #("content", json.string(text)),
          ..case reasoning {
            Some(reasoning) -> [#("reasoning_content", json.string(reasoning))]
            None -> []
          }
        ]
        let assert Ok(item) =
          json.parse(
            json.to_string(json.object(fields)),
            types.replay_decoder(types.ChatCompletions),
          )
        types.Replay(item)
      }),
    ]),
    qcheck.bounded_int(0, 6),
  )
}

/// No line of text crashes the reducer; it answers with a result.
pub fn arbitrary_chunk_data_never_crashes_the_chat_reducer_test() -> Nil {
  use data <- albedo_property.run(
    300,
    qcheck.from_generators(qcheck.string(), [
      qcheck.map(turn(), fn(turn) { string.join(encode(turn), "") }),
      qcheck.map(qcheck.string(), fn(text) { "{\"choices\":" <> text }),
    ]),
  )
  let _ = stream.feed(stream.new(types.ChatCompletions), sse.Event("", data))
  Nil
}

// ---- the reference encoder --------------------------------------------------

/// Each frame's data, ending with `[DONE]`.
fn encode(turn: Turn) -> List(String) {
  list.flatten([before_finish(turn), finish_frames(turn), ["[DONE]"]])
}

fn before_finish(turn: Turn) -> List(String) {
  let opening = [
    chunk(
      delta([
        #("role", json.string("assistant")),
        #("content", json.null()),
      ]),
      None,
      None,
    ),
  ]
  let reasoning =
    list.map(turn.reasoning, fn(text) {
      chunk(delta([#(turn.reasoning_field, json.string(text))]), None, None)
    })
  let texts =
    list.map(turn.texts, fn(text) {
      chunk(delta([#("content", json.string(text))]), None, None)
    })
  list.flatten([opening, reasoning, texts, tool_frames(turn.calls)])
}

/// The calls' fragments, interleaved: every call opens with its id and name,
/// then their argument fragments alternate between calls.
fn tool_frames(calls: List(Call)) -> List(String) {
  let indexed = list.index_map(calls, fn(call, index) { #(index, call) })
  let opening =
    list.map(indexed, fn(entry) {
      let #(index, call) = entry
      tool_chunk(index, [
        #("id", json.string(call.id)),
        #("type", json.string("function")),
        #(
          "function",
          json.object([
            #("name", json.string(call.name)),
            #("arguments", json.string("")),
          ]),
        ),
      ])
    })
  let longest =
    list.fold(calls, 0, fn(most, call) {
      int.max(most, list.length(call.arguments))
    })
  let fragments =
    positions(longest)
    |> list.flat_map(fn(position) {
      list.filter_map(indexed, fn(entry) {
        let #(index, call) = entry
        case list.drop(call.arguments, position) {
          [fragment, ..] ->
            Ok(
              tool_chunk(index, [
                #(
                  "function",
                  json.object([#("arguments", json.string(fragment))]),
                ),
              ]),
            )
          [] -> Error(Nil)
        }
      })
    })
  list.append(opening, fragments)
}

fn positions(count: Int) -> List(Int) {
  case count <= 0 {
    True -> []
    False -> list.append(positions(count - 1), [count - 1])
  }
}

fn tool_chunk(index: Int, fields: List(#(String, Json))) -> String {
  chunk(
    delta([
      #(
        "tool_calls",
        json.preprocessed_array([
          json.object([#("index", json.int(index)), ..fields]),
        ]),
      ),
    ]),
    None,
    None,
  )
}

/// The finish chunk, then OpenRouter's trailers: each repeats the finish with
/// the assistant role and empty content, and the last carries the usage.
fn finish_frames(turn: Turn) -> List(String) {
  let usage = option.map(turn.usage, usage_json)
  let empty =
    delta([#("content", json.string("")), #("role", json.string("assistant"))])
  case turn.trailers {
    0 -> [chunk(delta([]), Some(turn.finish), usage)]
    count -> [
      chunk(delta([]), Some(turn.finish), None),
      ..list.append(
        list.repeat(chunk(empty, Some(turn.finish), None), count - 1),
        [chunk(empty, Some(turn.finish), usage)],
      )
    ]
  }
}

/// `frames` with a chunk carrying `delta` and `finish` before `[DONE]`.
fn late(frames: List(String), delta: Json, finish: String) -> List(String) {
  list.append(list.take(frames, list.length(frames) - 1), [
    chunk(delta, Some(finish), None),
    "[DONE]",
  ])
}

fn delta(fields: List(#(String, Json))) -> Json {
  json.object(fields)
}

fn chunk(delta: Json, finish: Option(String), usage: Option(Json)) -> String {
  let choice =
    json.object([
      #("index", json.int(0)),
      #("delta", delta),
      #("finish_reason", json.nullable(finish, json.string)),
    ])
  json.object([
    #("id", json.string("chatcmpl-1")),
    #("choices", json.preprocessed_array([choice])),
    ..case usage {
      Some(usage) -> [#("usage", usage)]
      None -> []
    }
  ])
  |> json.to_string
}

fn usage_json(usage: #(Int, Int)) -> Json {
  json.object([
    #("prompt_tokens", json.int(usage.0)),
    #("completion_tokens", json.int(usage.1)),
  ])
}

fn finish(reason: String) -> types.Finish {
  case reason {
    "stop" -> types.Complete
    "tool_calls" -> types.ToolCalls
    "length" -> types.LengthLimit
    other -> types.OtherFinish(other)
  }
}

// ---- reading ----------------------------------------------------------------

/// Reads the frames as SSE bytes cut at `cuts`, through the parser and the
/// reducer, until a turn or an error.
fn read(frames: List(String), cuts: List(Int)) -> Read {
  let bytes =
    frames
    |> list.map(fn(data) { "data: " <> data <> "\n\n" })
    |> string.concat
    |> bit_array.from_string
  let start = #(
    sse.new(1_000_000),
    stream.new(types.ChatCompletions),
    Read(None, "", "", None),
  )
  let #(_, _, read) =
    list.fold(pieces(bytes, cuts), start, fn(state, piece) {
      let #(parser, reducer, read) = state
      case read.error, read.turn {
        None, None -> {
          let assert Ok(#(parser, events)) = sse.feed(parser, piece)
          let #(reducer, read) =
            list.fold(events, #(reducer, read), fn(state, event) {
              let #(reducer, read) = state
              case read.error, read.turn {
                None, None ->
                  case stream.feed(reducer, event) {
                    Error(error) -> #(reducer, Read(..read, error: Some(error)))
                    Ok(#(reducer, events, turn)) -> #(
                      reducer,
                      Read(..seen(read, events), turn:),
                    )
                  }
                _, _ -> state
              }
            })
          #(parser, reducer, read)
        }
        _, _ -> state
      }
    })
  read
}

fn seen(read: Read, events: List(types.Event)) -> Read {
  list.fold(events, read, fn(read, event) {
    case event {
      types.TextDelta(_, _, text) -> Read(..read, text: read.text <> text)
      types.ThinkingDelta(text) -> Read(..read, thinking: read.thinking <> text)
      _ -> read
    }
  })
}

/// `bytes` cut after each size in `cuts` in turn, the rest whole. A cut can
/// split a UTF-8 sequence.
fn pieces(bytes: BitArray, cuts: List(Int)) -> List(BitArray) {
  case cuts {
    [] -> [bytes]
    [size, ..rest] -> {
      let total = bit_array.byte_size(bytes)
      case size >= total {
        True -> [bytes]
        False -> {
          let assert Ok(head) = bit_array.slice(bytes, 0, size)
          let assert Ok(tail) = bit_array.slice(bytes, size, total - size)
          [head, ..pieces(tail, rest)]
        }
      }
    }
  }
}

// ---- generators -------------------------------------------------------------

fn turn() -> Generator(Turn) {
  use texts <- qcheck.bind(fragments(text()))
  use reasoning_field <- qcheck.bind(
    one_of(["reasoning_content", "reasoning", "reasoning_text"]),
  )
  use reasoning <- qcheck.bind(fragments(text()))
  use calls <- qcheck.bind(qcheck.generic_list(call(), qcheck.bounded_int(0, 3)))
  use finish <- qcheck.bind(case calls {
    [] -> one_of(["stop", "length"])
    _ -> qcheck.return("tool_calls")
  })
  use usage <- qcheck.bind(
    qcheck.option_from(qcheck.tuple2(
      qcheck.bounded_int(0, 500),
      qcheck.bounded_int(0, 500),
    )),
  )
  use trailers <- qcheck.map(qcheck.bounded_int(0, 2))
  // Ids follow the call's place, so they are unique, as a provider's are.
  let calls =
    list.index_map(calls, fn(call, index) {
      Call(..call, id: "call_" <> int.to_string(index))
    })
  Turn(texts, reasoning_field, reasoning, calls, finish, usage, trailers)
}

fn call() -> Generator(Call) {
  qcheck.map2(
    one_of(["python", "read_file"]),
    fragments(one_of(["{", "\"x\":", "1", "}", "\"é\"", " "])),
    fn(name, arguments) { Call("", name, arguments) },
  )
}

/// Short nonempty fragments with multibyte and combining characters.
fn text() -> Generator(String) {
  one_of(["a", " ", "é", "e\u{301}", "日本", "🚀x", "\n", "\"q\""])
}

fn fragments(fragment: Generator(String)) -> Generator(List(String)) {
  qcheck.generic_list(fragment, qcheck.bounded_int(0, 4))
}

/// Byte sizes to cut the stream at: often tiny, so cuts fall inside a line,
/// a field name, or a UTF-8 sequence.
fn cuts() -> Generator(List(Int)) {
  qcheck.generic_list(
    qcheck.from_generators(qcheck.bounded_int(1, 3), [
      qcheck.bounded_int(1, 40),
      qcheck.bounded_int(40, 400),
    ]),
    qcheck.bounded_int(0, 30),
  )
}

fn one_of(values: List(String)) -> Generator(String) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}

/// An eunit test with a timeout long enough for a discovery budget.
fn timeout(run: fn() -> Nil) -> #(Atom, Int, fn() -> Nil) {
  #(atom_create("timeout"), 3600, run)
}

pub type Atom

@external(erlang, "erlang", "binary_to_atom")
fn atom_create(name: String) -> Atom
