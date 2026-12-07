//// What albedo sends Mistral and how it reads Mistral's stream. Mistral
//// refuses any request field it does not document and has shapes of its
//// own: no `stream_options` or `max_completion_tokens`, `max_tokens` instead,
//// the session as `prompt_cache_key`, no assistant message without content or
//// calls, tool call ids of nine letters and digits, no user message straight
//// after tool results, and thinking as typed content chunks. The defects are
//// a refused request (a field, an empty message, a bad id, a user turn after
//// results), a tool result that no longer pairs with its call, and thinking
//// lost or sent to a request that does not reason.

import albedo_ext_mistral/extension as mistral
import albedo_ext_mistral/wire
import albedo_model as types
import albedo_model_stream
import albedo_property
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/string_tree
import qcheck.{type Generator}

const documented = [
  "model", "messages", "stream", "n", "tools", "tool_choice",
  "parallel_tool_calls", "max_tokens", "temperature", "top_p", "stop",
  "reasoning_effort", "response_format", "prompt_cache_key",
]

const bridge = "I have processed the tool results."

/// Any history Mistral is sent keeps to its documented fields and shapes,
/// and every tool result still pairs with its call.
pub fn any_history_is_sent_in_the_shape_mistral_takes_test() -> Nil {
  use #(history, effort) <- albedo_property.run(
    300,
    qcheck.tuple2(history(), qcheck.option_from(effort())),
  )
  let request =
    types.Request(
      "mistral-medium-latest",
      Some("be brief"),
      history,
      [],
      Some(1000),
      types.Options(..types.defaults, effort: effort, cache: True),
    )
  let assert Ok(sent) = wire.body("session-1", request)
  let assert Ok(body) =
    json.parse(
      string_tree.to_string(sent),
      decode.dict(decode.string, decode.dynamic),
    )
  dict.each(body, fn(key, _) {
    assert list.contains(documented, key)
      as { key <> " is not a Mistral field" }
  })
  assert dict.get(body, "prompt_cache_key") == Ok(dynamic.string("session-1"))
  let assert Ok(messages) = dict.get(body, "messages")
  let assert Ok(messages) = decode.run(messages, decode.list(decode.dynamic))
  let thinking = case effort {
    None | Some(types.NoReasoning) -> False
    Some(_) -> True
  }
  check_messages(messages, thinking, [], "")
}

/// Walks the messages in order with the call ids seen so far and the role
/// before.
fn check_messages(
  messages: List(Dynamic),
  thinking: Bool,
  calls: List(String),
  previous: String,
) -> Nil {
  case messages {
    [] -> Nil
    [message, ..rest] -> {
      let role = text(message, ["role"])
      let keys =
        decode.run(message, decode.dict(decode.string, decode.dynamic))
        |> result.map(dict.keys)
        |> result.unwrap([])
      assert !list.any(keys, list.contains(
        ["reasoning", "reasoning_content", "refusal"],
        _,
      ))
      assert !{ previous == "tool" && role == "user" }
        as "a user message straight after tool results"
      let calls = case role {
        "assistant" -> {
          let ids =
            decode.run(
              message,
              decode.optional_field(
                "tool_calls",
                [],
                decode.list(decode.at(["id"], decode.string)),
                decode.success,
              ),
            )
            |> result.unwrap([])
          list.each(ids, fn(id) {
            assert string.code_unit_size(id) == 9 && alphanumeric(id)
              as { id <> " is no Mistral tool call id" }
          })
          let content =
            decode.run(
              message,
              decode.optional_field(
                "content",
                None,
                decode.optional(decode.string),
                decode.success,
              ),
            )
          let empty = content == Ok(None) || content == Ok(Some(""))
          assert !{ empty && ids == [] } as "an assistant message with nothing"
          case thinking {
            True -> Nil
            False -> {
              assert result.is_ok(decode.run(
                message,
                decode.at(["content"], decode.optional(decode.string)),
              ))
                as "thinking sent to a request that does not reason"
            }
          }
          list.append(calls, ids)
        }
        "tool" -> {
          assert list.contains(calls, text(message, ["tool_call_id"]))
            as "a tool result without its call"
          calls
        }
        _ -> calls
      }
      check_messages(rest, thinking, calls, role)
    }
  }
}

/// A call id that is not nine letters and digits is replaced by a stable one,
/// so the call and its result keep pairing across requests.
pub fn tool_call_ids_become_mistral_ids_stably_test() -> Nil {
  let ids = ["external-call", "ABCDEF123", "é1234567", "e\u{301}1234567"]
  let history =
    list.flatten([
      [types.User("first")],
      [replay_with_calls(ids)],
      list.map(ids, fn(id) { types.ToolOutput(id, "found", []) }),
      [types.User("continue")],
    ])
  let assert [assistant, ..tools] = sent_messages(history, None) |> list.drop(2)
  let expected = ["8621fb20b", "ABCDEF123", "0c7cbf77e", "62e4e14b1"]
  assert decode.run(
      assistant,
      decode.at(["tool_calls"], decode.list(decode.at(["id"], decode.string))),
    )
    == Ok(expected)
  assert list.take(tools, 4) |> list.map(text(_, ["tool_call_id"])) == expected
}

/// The images a tool result carries follow the results, after the bridge.
pub fn a_tool_results_images_follow_a_bridge_test() -> Nil {
  let assert Ok(image) = types.image("image/png", "aGk=", 1, 1, 2)
  let messages =
    sent_messages(
      [
        types.User("draw"),
        replay_with_calls(["ABCDEF123"]),
        types.ToolOutput("ABCDEF123", "", [image]),
      ],
      None,
    )
  let roles = list.map(messages, text(_, ["role"]))
  assert roles == ["system", "user", "assistant", "tool", "assistant", "user"]
  let assert [_, _, _, tool, said, images] = messages
  assert text(tool, ["content"]) == "(see attached image)"
  assert text(said, ["content"]) == bridge
  assert decode.run(images, decode.at(["content"], decode.list(decode.dynamic)))
    |> result.map(list.length)
    == Ok(2)
}

/// Thinking goes back as Mistral's typed chunks to a request that reasons,
/// and is left out of one that does not.
pub fn thinking_replays_as_typed_chunks_only_when_the_request_reasons_test() -> Nil {
  let assert Ok(item) =
    json.parse(
      "{\"role\":\"assistant\",\"content\":\"It is 42.\",\"reasoning_content\":\"six sevens are 42\"}",
      types.replay_decoder(types.ChatCompletions),
    )
  let history = [
    types.User("multiply"),
    types.Replay(item),
    types.User("again"),
  ]
  let assert [_, _, reasoning, _] = sent_messages(history, Some(types.High))
  assert decode.run(
      reasoning,
      decode.at(["content"], decode.list(decode.at(["type"], decode.string))),
    )
    == Ok(["thinking", "text"])
  let assert [_, _, plain, _] = sent_messages(history, Some(types.NoReasoning))
  assert text(plain, ["content"]) == "It is 42."
}

/// Mistral streams thinking as typed content chunks, then plain text.
pub fn a_thinking_stream_reads_as_thinking_then_text_test() -> Nil {
  let thinking = fn(text) {
    "{\"type\":\"thinking\",\"thinking\":[{\"type\":\"text\",\"text\":\""
    <> text
    <> "\"}]}"
  }
  let chunk = fn(delta, finish) {
    "{\"id\":\"m\",\"object\":\"chat.completion.chunk\",\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":"
    <> delta
    <> ",\"finish_reason\":"
    <> finish
    <> "}]}"
  }
  let frames = [
    chunk(
      "{\"role\":\"assistant\",\"content\":["
        <> thinking("six sevens")
        <> "],\"index\":0,\"tool_call_id\":null}",
      "null",
    ),
    chunk(
      "{\"content\":["
        <> thinking(" are 42")
        <> ",{\"type\":\"text\",\"text\":\"It is \"}]}",
      "null",
    ),
    chunk("{\"content\":\"42.\"}", "null"),
    chunk("{\"content\":\"\"}", "\"stop\""),
    "[DONE]",
  ]
  let events = read(wire.reducer(), frames, [])
  let thought =
    list.filter_map(events, fn(event) {
      case event {
        types.ThinkingDelta(text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
  let said =
    list.filter_map(events, fn(event) {
      case event {
        types.TextDelta(_, _, text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
  assert string.concat(thought) == "six sevens are 42"
  assert string.concat(said) == "It is 42."
}

/// The picker lists the models the API marks as chatting and calling tools.
pub fn the_picker_lists_chat_models_that_call_tools_test() -> Nil {
  let body =
    "{\"object\":\"list\",\"data\":[{\"id\":\"mistral-medium-latest\",\"capabilities\":{\"completion_chat\":true,\"function_calling\":true}},{\"id\":\"mistral-embed\",\"capabilities\":{\"completion_chat\":false,\"function_calling\":false}},{\"id\":\"mistral-ocr-latest\",\"capabilities\":{\"completion_chat\":true,\"function_calling\":false}}]}"
  assert mistral.chat_model_ids(bit_array.from_string(body))
    == Ok(["mistral-medium-latest"])
}

// ---- helpers -----------------------------------------------------------------

/// Every event the reducer emits for `frames`, which must end in a turn.
fn read(
  reducer: albedo_model_stream.Reducer,
  frames: List(String),
  seen: List(types.Event),
) -> List(types.Event) {
  let assert [data, ..rest] = frames as "the stream ended without a turn"
  let assert Ok(#(next, events, turn)) = reducer.feed(data)
  let seen = list.append(seen, events)
  case turn {
    Some(_) -> seen
    None -> read(next, rest, seen)
  }
}

fn sent_messages(
  history: List(types.Input),
  effort: option.Option(types.Effort),
) -> List(Dynamic) {
  let request =
    types.Request(
      "mistral-medium-latest",
      Some("be brief"),
      history,
      [],
      Some(1000),
      types.Options(..types.defaults, effort: effort),
    )
  let assert Ok(sent) = wire.body("session-1", request)
  let assert Ok(messages) =
    json.parse(
      string_tree.to_string(sent),
      decode.at(["messages"], decode.list(decode.dynamic)),
    )
  messages
}

fn replay_with_calls(ids: List(String)) -> types.Input {
  let calls =
    list.map(ids, fn(id) {
      json.object([
        #("id", json.string(id)),
        #("type", json.string("function")),
        #(
          "function",
          json.object([
            #("name", json.string("lookup")),
            #("arguments", json.string("{}")),
          ]),
        ),
      ])
    })
  let assert Ok(item) =
    json.parse(
      json.to_string(
        json.object([
          #("role", json.string("assistant")),
          #("content", json.null()),
          #("tool_calls", json.preprocessed_array(calls)),
        ]),
      ),
      types.replay_decoder(types.ChatCompletions),
    )
  types.Replay(item)
}

fn text(value: Dynamic, path: List(String)) -> String {
  decode.run(value, decode.at(path, decode.string)) |> result.unwrap("")
}

fn alphanumeric(text: String) -> Bool {
  string.to_graphemes(text)
  |> list.all(fn(c) {
    string.contains(
      "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789",
      c,
    )
  })
}

// ---- generators --------------------------------------------------------------

fn history() -> Generator(List(types.Input)) {
  qcheck.generic_list(input(), qcheck.bounded_int(0, 8))
  |> qcheck.map(paired)
}

/// Inputs as a session holds them: each tool result follows the call that
/// asked for it.
fn paired(inputs: List(types.Input)) -> List(types.Input) {
  list.flat_map(inputs, fn(input) {
    case input {
      types.ToolOutput(id, text, images) -> [
        replay_with_calls([id]),
        types.ToolOutput(id, text, images),
      ]
      other -> [other]
    }
  })
}

fn input() -> Generator(types.Input) {
  qcheck.from_generators(qcheck.map(say(), types.User), [
    qcheck.map(say(), types.Assistant),
    qcheck.map2(call_id(), say(), fn(id, text) {
      types.ToolOutput(id, text, [])
    }),
    qcheck.map2(say(), qcheck.option_from(say()), fn(text, reasoning) {
      let fields = [
        #("role", json.string("assistant")),
        #("content", case text {
          "" -> json.null()
          text -> json.string(text)
        }),
        ..case reasoning {
          Some(r) -> [#("reasoning_content", json.string(r))]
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
  ])
}

fn say() -> Generator(String) {
  one_of(["", "hi", "é", "42"])
}

fn call_id() -> Generator(String) {
  one_of(["external-call", "ABCDEF123", "call_" <> int.to_string(7), "é1234567"])
}

fn effort() -> Generator(types.Effort) {
  qcheck.from_generators(qcheck.return(types.NoReasoning), [
    qcheck.return(types.High),
  ])
}

fn one_of(values: List(String)) -> Generator(String) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}
