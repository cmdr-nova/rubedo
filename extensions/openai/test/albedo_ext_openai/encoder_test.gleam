import albedo_ext_openai/extension
import albedo_http/body as request_body
import albedo_model as types
import albedo_openai
import albedo_openai/request as wire
import gleam/bit_array
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string_tree

const fireworks = "https://api.fireworks.ai/inference/v1"

pub fn fireworks_responses_bodies_go_out_gzipped_test() -> Nil {
  use base <- list.each([fireworks, fireworks <> "/"])
  assert coding(types.Responses, base, []) == Some("gzip")
}

pub fn a_gzipped_body_decodes_to_the_plain_request_with_its_tool_calls_test() -> Nil {
  let request = tool_request()
  let assert Ok(plain) = wire.encode(types.Responses, request)
  let client = albedo_openai.client(types.Responses, fireworks, "")
  let assert Ok(body) = extension.encoder(client, [])(types.Responses, request)
  let assert #(Some("gzip"), sent) = request_body.encode(body)
  let assert Ok(sent) = request_body.materialize(sent)
  assert gunzip(sent) == bit_array.from_string(string_tree.to_string(plain))
}

pub fn only_the_exact_fireworks_root_is_gzipped_test() -> Nil {
  use base <- list.each([
    "http://api.fireworks.ai/inference/v1",
    "https://api.fireworks.ai/inference/v1//",
    "https://api.fireworks.ai/inference/v1?x=1",
    "https://api.fireworks.ai/inference/v1.evil",
    "https://api.fireworks.ai/inference",
    "https://api.fireworks.ai/v1",
    "https://api.fireworks.ai.evil/inference/v1",
    "https://evil.api.fireworks.ai/inference/v1",
    "https://user@api.fireworks.ai/inference/v1",
    "https://api.fireworks.ai:443/inference/v1",
    "https://API.FIREWORKS.AI/inference/v1",
    "https://example.com/inference/v1",
  ])
  assert coding(types.Responses, base, []) == None
}

pub fn fireworks_chat_completions_stay_plain_test() -> Nil {
  assert coding(types.ChatCompletions, fireworks, []) == None
}

pub fn a_profile_content_encoding_keeps_its_own_body_test() -> Nil {
  use base <- list.each([fireworks, "https://api.openai.com/v1"])
  use name <- list.each(["content-encoding", "Content-Encoding"])
  assert coding(types.Responses, base, [#(name, "identity")]) == None
}

pub fn openai_responses_keep_zstd_test() -> Nil {
  assert coding(types.Responses, "https://api.openai.com/v1", [])
    == Some("zstd")
  assert coding(types.ChatCompletions, "https://api.openai.com/v1", []) == None
}

fn coding(
  protocol: types.Protocol,
  base_url: String,
  custom: List(#(String, String)),
) -> option.Option(String) {
  let client = albedo_openai.client(protocol, base_url, "")
  let request = albedo_openai.request("m", [types.User("hi")])
  let assert Ok(body) = extension.encoder(client, custom)(protocol, request)
  request_body.encode(body).0
}

fn tool_request() -> types.Request {
  let assert Ok(call) =
    types.replay_from_json(
      types.Responses,
      json.object([
        #("type", json.string("function_call")),
        #("call_id", json.string("call_1")),
        #("name", json.string("run")),
        #("arguments", json.string("{\"cmd\":\"ls\"}")),
      ]),
    )
  types.Request(
    "accounts/fireworks/models/kimi-k2",
    Some("be brief"),
    [
      types.User("list the files"),
      types.Replay(call),
      types.ToolOutput("call_1", "README.md\nsrc", []),
    ],
    [
      types.Tool(
        "run",
        "runs a command",
        json.object([#("type", json.string("object"))]),
        False,
      ),
    ],
    None,
    types.defaults,
  )
}

@external(erlang, "zlib", "gunzip")
fn gunzip(bytes: BitArray) -> BitArray
