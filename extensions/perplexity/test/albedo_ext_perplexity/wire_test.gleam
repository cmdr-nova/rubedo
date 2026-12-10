//// What albedo sends Perplexity's Agent API and how it reads its refusals.
//// The Agent API takes the OpenAI Responses schema as Perplexity documents
//// it: `type` on every input item, no fields it does not take, `/agent` as
//// the route. The defects: a refused request (an undocumented field, an input
//// item without a type, a replayed output item it never takes as input), a
//// priority request for a model the tier does not cover reaching the API,
//// and a dropped model's 400 not pointing at the picker.

import albedo_ext_perplexity/extension as perplexity
import albedo_ext_perplexity/wire
import albedo_model as types
import albedo_openai
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/string_tree

const documented = [
  "model", "stream", "store", "input", "instructions", "max_output_tokens",
  "tools", "tool_choice", "reasoning", "temperature", "top_p", "response_format",
  "service_tier",
]

pub fn the_agent_api_gets_perplexitys_own_responses_body_test() -> Nil {
  let id =
    "toolu_01AbCdEfGhIjKlMnOpQrStUv__albedo__0123456789abcdef0123456789abcdef"
  let assert Ok(call) =
    json.parse(
      "{\"type\":\"function_call\",\"call_id\":\""
        <> id
        <> "\",\"name\":\"python\",\"arguments\":\"{}\",\"status\":\"completed\"}",
      types.replay_decoder(types.Responses),
    )
  let assert Ok(search) =
    json.parse(
      "{\"type\":\"search_results\",\"results\":[]}",
      types.replay_decoder(types.Responses),
    )
  let request =
    types.Request(
      "openai/gpt-5.6-sol",
      Some("be brief"),
      [
        types.User("what is new"),
        types.Replay(search),
        types.Replay(call),
        types.ToolOutput(id, "42", []),
        types.Assistant("it is 42"),
      ],
      [types.Tool("python", "run", json.object([]), False)],
      Some(128_000),
      types.Options(..types.defaults, effort: Some(types.High)),
    )
  let assert Ok(exchange) = wire.encode(client(), request)
  assert string.ends_with(exchange.url, "/agent")
  assert list.contains(exchange.headers, #("authorization", "Bearer key"))
  let body = body(exchange)
  dict.each(body, fn(key, _) {
    assert list.contains(documented, key)
      as { key <> " is not an Agent API field" }
  })
  assert dict.get(body, "stream") == Ok(dynamic.bool(True))
  assert dict.get(body, "store") == Ok(dynamic.bool(False))
  assert !dict.has_key(body, "service_tier")
  let assert Ok(input) = dict.get(body, "input")
  let assert Ok(kinds) =
    decode.run(input, decode.list(decode.at(["type"], decode.string)))
  // The search results only Perplexity produces are not sent back; the call
  // is replayed beside its result, under an id short enough for Responses.
  assert kinds
    == ["message", "function_call", "function_call_output", "message"]
  let assert Ok(items) = decode.run(input, decode.list(decode.dynamic))
  let assert [_, replayed, result, _] = items
  assert text(replayed, ["call_id"]) == text(result, ["call_id"])
  assert string.length(text(result, ["call_id"])) <= 64
  assert text(result, ["output"]) == "42"
}

/// fix(openai): a call the provider sent with broken or non-object arguments
/// is replayed with `{}`, so the Agent API does not refuse every later turn.
pub fn unusable_call_arguments_are_replayed_as_an_empty_object_test() -> Nil {
  let call = fn(id, arguments) {
    let assert Ok(item) =
      json.parse(
        json.to_string(
          json.object([
            #("type", json.string("function_call")),
            #("call_id", json.string(id)),
            #("name", json.string("python")),
            #("arguments", json.string(arguments)),
          ]),
        ),
        types.replay_decoder(types.Responses),
      )
    types.Replay(item)
  }
  let request =
    types.Request(
      "openai/gpt-5.6-sol",
      None,
      [
        types.User("run a cell"),
        call("bad", "{\"code\":\"# wait</｜DSML｜ parameter>"),
        call("list", "[1]"),
        call("good", "{ \"code\" : \"print(42)\" }"),
      ],
      [types.Tool("python", "run", json.object([]), False)],
      None,
      types.defaults,
    )
  let assert Ok(exchange) = wire.encode(client(), request)
  let assert Ok(input) = dict.get(body(exchange), "input")
  let assert Ok([_, ..calls]) = decode.run(input, decode.list(decode.dynamic))
  assert list.map(calls, fn(item) { text(item, ["arguments"]) })
    == ["{}", "{}", "{ \"code\" : \"print(42)\" }"]
}

/// The priority tier goes only to the models Perplexity documents it for; any
/// other is refused before a request is made.
pub fn priority_is_sent_only_for_a_documented_model_test() -> Nil {
  let request = fn(model) {
    types.Request(model, None, [types.User("hi")], [], None, types.defaults)
  }
  let assert Ok(exchange) =
    wire.encode_for_mode(client(), request("openai/gpt-5.6-sol"), True)
  assert dict.get(body(exchange), "service_tier")
    == Ok(dynamic.string("priority"))
  let assert Ok(standard) =
    wire.encode_for_mode(client(), request("openai/gpt-5.6-sol"), False)
  assert !dict.has_key(body(standard), "service_tier")
  let assert Error(types.InvalidRequest(_)) =
    wire.encode_for_mode(client(), request("perplexity/kimi-k3"), True)
  Nil
}

/// A model the Agent API dropped answers 400 in prose; the person is told to
/// pick another model rather than shown the body.
pub fn a_dropped_model_points_at_the_picker_test() -> Nil {
  let refused =
    wire.refusal(
      400,
      "{\"error\":{\"message\":\"validation failed: model \\\"openai/does-not-exist\\\" is not supported\"}}",
    )
  let assert types.Refused(types.ModelUnavailable, Some(400), _) = refused
  let assert Some(explained) = perplexity.explain(refused)
  assert string.contains(explained, "choose another in /model")
}

/// The picker lists the models the Agent API lists, in its own words.
pub fn the_picker_lists_what_the_agent_api_lists_test() -> Nil {
  assert perplexity.model_ids(bit_array.from_string(
      "{\"data\":[{\"id\":\"openai/gpt-5.6-sol\"},{\"id\":\"perplexity/kimi-k3\"}]}",
    ))
    == Ok(["openai/gpt-5.6-sol", "perplexity/kimi-k3"])
}

fn client() -> albedo_openai.Client {
  albedo_openai.client(types.Responses, "http://127.0.0.1:9/v1/", "key")
}

fn body(exchange: albedo_openai.Exchange) -> dict.Dict(String, Dynamic) {
  let assert Ok(body) =
    json.parse(
      string_tree.to_string(exchange.body),
      decode.dict(decode.string, decode.dynamic),
    )
  body
}

fn text(value: Dynamic, path: List(String)) -> String {
  decode.run(value, decode.at(path, decode.string)) |> result.unwrap("")
}
