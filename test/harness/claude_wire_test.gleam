//// The Anthropic native Messages wire shape is not exercised by the E2E fake
//// provider, so these tests guard exact paid-mode encoding without credentials.

import albedo/harness/extensions/claude/fast
import albedo/harness/extensions/claude/wire
import albedo/openai_api
import albedo/openai_api/types
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}
import gleam/string
import gleam/string_tree

const api_key = wire.ApiKey("fixture-key")

const home = "/nonexistent"

fn request(model: String) -> types.Request {
  types.Request(
    model,
    None,
    [types.User("hello")],
    [],
    Some(64_000),
    types.defaults,
  )
}

fn parsed(body: string_tree.StringTree) -> dynamic.Dynamic {
  let assert Ok(value) = json.parse(string_tree.to_string(body), decode.dynamic)
  value
}

pub fn fast_mode_encodes_speed_and_requires_beta_only_for_preview_models_test() -> Nil {
  let assert Ok(openai_api.Exchange(body: ga_body, headers: ga_headers, ..)) =
    wire.encode_for_mode(home, api_key, request("claude-opus-5-5"), [], True)
  let ga = parsed(ga_body)
  let assert Ok("fast") = decode.run(ga, decode.at(["speed"], decode.string))
  let assert Ok(beta_header) = dict_header(ga_headers)
  assert !string.contains(beta_header, "fast-mode-2026-02-01")

  let assert Ok(openai_api.Exchange(
    body: preview_body,
    headers: preview_headers,
    ..,
  )) = wire.encode_for_mode(home, api_key, request("claude-opus-5"), [], True)
  let preview = parsed(preview_body)
  let assert Ok("fast") =
    decode.run(preview, decode.at(["speed"], decode.string))
  let assert Ok(preview_beta) = dict_header(preview_headers)
  assert string.contains(preview_beta, "fast-mode-2026-02-01")
}

pub fn ordinary_encoder_does_not_add_fast_payload_or_beta_test() -> Nil {
  let assert Ok(openai_api.Exchange(body: body, headers: headers, ..)) =
    wire.encode(home, api_key, request("claude-opus-5-5"))
  let value = parsed(body)
  let assert Error(_) = decode.run(value, decode.at(["speed"], decode.string))
  let assert Ok(beta_header) = dict_header(headers)
  assert !string.contains(beta_header, "fast-mode-2026-02-01")
}

pub fn fast_compatibility_is_exact_and_fails_closed_test() -> Nil {
  assert fast.for_model("claude-opus-5-5") != None
  assert fast.for_model("claude-opus-5") != None
  assert fast.for_model("claude-opus-4-8") != None
  assert fast.for_model("claude-opus-4-6") == None
  assert fast.for_model("claude-opus-5-5-20260101") == None
  assert fast.for_model("claude-opus-5-alias") == None
}

fn dict_header(headers: List(#(String, String))) -> Result(String, Nil) {
  headers
  |> dict.from_list
  |> dict.get("anthropic-beta")
}
