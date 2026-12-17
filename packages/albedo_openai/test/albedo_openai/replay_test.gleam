//// Tool calls replayed to an OpenAI-style provider. A provider can stream
//// arguments that are broken JSON or not an object, the tool refuses them,
//// and the stored turn keeps them. The defects: such arguments reaching the
//// provider again, so a strict backend refuses every later request; arguments
//// over the backend's size limit also reaching it; valid
//// arguments rewritten, which changes what the model sees and breaks prompt
//// caching; other fields of the call lost; and the stored replay changed.
//// The chat-to-Responses bridge and both encoders are checked together, since
//// each path builds its own call items.

import albedo_model as types
import albedo_openai/bridge
import albedo_openai/request
import albedo_property
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/string
import qcheck.{type Generator}

/// Arguments as a provider sent them, and whether they are a JSON object,
/// known from how the case was built rather than by parsing it.
type Arguments {
  Arguments(text: String, object: Bool)
}

pub fn only_object_arguments_reach_the_provider_unchanged_test() -> Nil {
  use calls <- albedo_property.run(
    200,
    albedo_property.sequence([#(1, arguments())], 1, 4),
  )
  let calls =
    list.index_map(calls, fn(arguments, i) { #(call_id(i), arguments) })
  let expected =
    list.map(calls, fn(call) {
      #(call.0, case { call.1 }.object {
        True -> { call.1 }.text
        False -> "{}"
      })
    })

  let chat = chat_message(calls)
  let stored = json.to_string(types.replay_json(chat))
  let assert Ok([sent]) =
    request.inputs(types.ChatCompletions, [types.Replay(chat)])
  let assert Ok(sent_calls) =
    decode.run(
      json_value(sent),
      decode.at(
        ["tool_calls"],
        decode.list({
          use id <- decode.field("id", decode.string)
          use arguments <- decode.subfield(
            ["function", "arguments"],
            decode.string,
          )
          use name <- decode.subfield(["function", "name"], decode.string)
          decode.success(#(id, arguments, name))
        }),
      ),
    )
  assert list.map(sent_calls, fn(call) { #(call.0, call.1) }) == expected
  assert list.all(sent_calls, fn(call) { call.2 == "python" })
  assert json.to_string(types.replay_json(chat)) == stored

  let items = list.map(calls, responses_call)
  let assert Ok(sent) =
    request.inputs(types.Responses, list.map(items, types.Replay))
  assert list.map(sent, responses_arguments) == expected

  let assert Ok(bridged) = bridge.responses_inputs([types.Replay(chat)])
  let assert Ok(sent) = request.inputs(types.Responses, bridged)
  assert list.map(sent, responses_arguments) == expected
}

/// fix(openai): a mixed call message keeps every field it carried, on the
/// message, on each call, and on its function, when one call is repaired.
pub fn a_repaired_chat_call_keeps_its_other_fields_test() -> Nil {
  let raw =
    "{\"role\":\"assistant\",\"content\":null,\"provider_extra\":{\"token\":7},\"tool_calls\":[{\"id\":\"bad\",\"type\":\"function\",\"extra\":true,\"function\":{\"name\":\"python\",\"arguments\":\"{broken\",\"extra\":9}},{\"id\":\"good\",\"type\":\"function\",\"function\":{\"name\":\"python\",\"arguments\":\"{ \\\"code\\\" : 42 }\"}}]}"
  let assert Ok(item) =
    json.parse(raw, types.replay_decoder(types.ChatCompletions))
  let assert Ok([encoded]) =
    request.inputs(types.ChatCompletions, [types.Replay(item)])
  let encoded = json_value(encoded)
  let assert Ok([bad, _]) =
    decode.run(encoded, decode.at(["tool_calls"], decode.list(decode.dynamic)))
  assert decode.run(bad, decode.at(["extra"], decode.bool)) == Ok(True)
  assert decode.run(bad, decode.at(["function", "extra"], decode.int)) == Ok(9)
  assert decode.run(encoded, decode.at(["provider_extra", "token"], decode.int))
    == Ok(7)
}

/// fix(openai): the Responses API refuses a `call_id` over 64 characters, as
/// the proxy's carried ids are. Native and bridged calls send a long id as the
/// same short one their output does, distinct ids stay distinct, and ids within
/// the limit go unchanged so cached prefixes hold.
pub fn long_call_ids_pair_within_the_responses_limit_test() -> Nil {
  let carried =
    "toolu_01AbCdEfGhIjKlMnOpQrStUv__albedo__0123456789abcdef0123456789abcdef"
  use lengths <- albedo_property.run(
    200,
    albedo_property.sequence([#(1, qcheck.bounded_int(1, 120))], 1, 4),
  )
  let ids =
    list.index_map(lengths, fn(length, i) {
      string.pad_end("toolu_" <> int.to_string(i) <> "_", length, "x")
    })
  let ids = [carried, ..ids]
  let calls = list.map(ids, fn(id) { #(id, Arguments("{}", True)) })
  let outputs = list.map(ids, types.ToolOutput(_, "ok", []))
  let native = list.map(calls, fn(call) { types.Replay(responses_call(call)) })
  let assert Ok(bridged) =
    bridge.responses_inputs([types.Replay(chat_message(calls))])
  use calls <- list.each([native, bridged])
  let assert Ok(sent) =
    request.inputs(types.Responses, list.append(calls, outputs))
  let #(call_ids, output_ids) =
    list.map(sent, sent_call_id) |> list.split(list.length(ids))
  assert call_ids == output_ids
  assert list.unique(call_ids) == call_ids
  use #(id, sent) <- list.each(list.zip(ids, call_ids))
  assert string.length(sent) <= 64
  assert string.length(id) > 64 || sent == id
}

pub fn oversized_arguments_are_replayed_as_empty_object_test() -> Nil {
  let arguments =
    json.object([#("code", json.string(string.repeat(" ", 1_048_576)))])
    |> json.to_string
  let chat = chat_message([#("call-1", Arguments(arguments, True))])
  let stored = json.to_string(types.replay_json(chat))
  let assert Ok([sent]) =
    request.inputs(types.ChatCompletions, [types.Replay(chat)])
  let assert Ok([call]) =
    decode.run(
      json_value(sent),
      decode.at(["tool_calls"], decode.list(decode.dynamic)),
    )
  assert decode.run(call, decode.at(["function", "arguments"], decode.string))
    == Ok("{}")
  assert json.to_string(types.replay_json(chat)) == stored

  let item = responses_call(#("call-1", Arguments(arguments, True)))
  let assert Ok([sent]) = request.inputs(types.Responses, [types.Replay(item)])
  assert responses_arguments(sent) == #("call-1", "{}")

  let assert Ok(bridged) = bridge.responses_inputs([types.Replay(chat)])
  let assert Ok(sent) = request.inputs(types.Responses, bridged)
  assert list.map(sent, responses_arguments) == [#("call-1", "{}")]
}

fn sent_call_id(item: json.Json) -> String {
  let assert Ok(id) =
    decode.run(
      json_value(item),
      decode.field("call_id", decode.string, decode.success),
    )
  id
}

fn arguments() -> Generator(Arguments) {
  let fixed = [
    Arguments("{}", True),
    Arguments("{ \"code\" : \"print(42)\" }", True),
    Arguments("{\"a\":[1,{\"b\":null}],\"é\":\"日本\"}", True),
    Arguments("", False),
    Arguments("{", False),
    Arguments("{broken", False),
    Arguments("{\"code\": \"# wait</｜DSML｜ parameter>", False),
    Arguments("{\"a\":1}}", False),
    Arguments("[1]", False),
    Arguments("null", False),
    Arguments("42", False),
    Arguments("\"x\"", False),
    Arguments("true", False),
  ]
  // A generated object, then the same text cut before its closing brace.
  let generated =
    qcheck.tuple2(qcheck.string(), qcheck.string())
    |> qcheck.map(fn(pair) {
      json.object([#(pair.0, json.string(pair.1))]) |> json.to_string
    })
  qcheck.from_weighted_generators(#(2, pick(fixed)), [
    #(1, qcheck.map(generated, Arguments(_, True))),
    #(
      1,
      qcheck.map(generated, fn(text) {
        Arguments(string.drop_end(text, 1), False)
      }),
    ),
  ])
}

fn pick(choices: List(a)) -> Generator(a) {
  qcheck.bounded_int(0, list.length(choices) - 1)
  |> qcheck.map(fn(index) {
    let assert Ok(choice) = list.drop(choices, index) |> list.first
    choice
  })
}

fn call_id(index: Int) -> String {
  "call-" <> int.to_string(index)
}

fn chat_message(calls: List(#(String, Arguments))) -> types.ReplayItem {
  let raw =
    json.object([
      #("role", json.string("assistant")),
      #("content", json.null()),
      #(
        "tool_calls",
        json.array(calls, fn(call) {
          json.object([
            #("id", json.string(call.0)),
            #("type", json.string("function")),
            #(
              "function",
              json.object([
                #("name", json.string("python")),
                #("arguments", json.string({ call.1 }.text)),
              ]),
            ),
          ])
        }),
      ),
    ])
    |> json.to_string
  let assert Ok(item) =
    json.parse(raw, types.replay_decoder(types.ChatCompletions))
  item
}

fn responses_call(call: #(String, Arguments)) -> types.ReplayItem {
  let raw =
    json.object([
      #("type", json.string("function_call")),
      #("call_id", json.string(call.0)),
      #("name", json.string("python")),
      #("arguments", json.string({ call.1 }.text)),
    ])
    |> json.to_string
  let assert Ok(item) = json.parse(raw, types.replay_decoder(types.Responses))
  item
}

fn responses_arguments(item: json.Json) -> #(String, String) {
  let assert Ok(pair) =
    decode.run(json_value(item), {
      use id <- decode.field("call_id", decode.string)
      use arguments <- decode.field("arguments", decode.string)
      decode.success(#(id, arguments))
    })
  pair
}

fn json_value(value: json.Json) -> decode.Dynamic {
  let assert Ok(value) = json.parse(json.to_string(value), decode.dynamic)
  value
}
