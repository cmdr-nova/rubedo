//// Bedrock's CountTokens takes a Converse request or a Claude InvokeModel body
//// and a body-signed request, which the E2E fake cannot sign or verify.
//// These offline tests check the input each API sends and the signed endpoint.

import albedo/harness/extensions/bedrock/converse_wire
import albedo/harness/extensions/bedrock/count
import albedo/harness/extensions/bedrock/sigv4
import albedo/harness/extensions/bedrock/wire
import albedo/harness/sdk/token_count
import albedo/openai_api/types
import gleam/bit_array
import gleam/crypto
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}
import gleam/string

const base_url = "https://bedrock-runtime.us-east-1.amazonaws.com"

fn request(model: String) -> types.Request {
  types.Request(
    ..types.Request(
      model,
      Some("be brief"),
      [types.User("hello")],
      [],
      Some(1024),
      types.defaults,
    ),
    tools: [
      types.Tool(
        "read",
        "reads",
        json.object([#("type", json.string("object"))]),
        False,
      ),
    ],
  )
}

pub fn a_converse_count_carries_the_prompt_and_no_inference_settings_test() -> Nil {
  let assert Ok(input) =
    converse_wire.count_input(request("anthropic.claude-sonnet-5"))
  let text = json.to_string(input)
  assert string.starts_with(text, "{\"converse\":")
  assert string.contains(text, "\"messages\"")
  assert string.contains(text, "hello")
  assert string.contains(text, "\"system\"")
  assert string.contains(text, "\"toolConfig\"")
  assert !string.contains(text, "inferenceConfig")
  assert !string.contains(text, "maxTokens")
}

pub fn a_messages_count_is_the_invoke_body_in_base64_test() -> Nil {
  let assert Ok(input) = wire.count_input(request("anthropic.claude-sonnet-5"))
  let text = json.to_string(input)
  assert string.starts_with(text, "{\"invokeModel\":{\"body\":\"")
  let assert Ok(body) =
    json.parse(text, decode.at(["invokeModel", "body"], decode.string))
  let assert Ok(bytes) = bit_array.base64_decode(body)
  let assert Ok(invoke) = bit_array.to_string(bytes)
  assert string.contains(invoke, "\"anthropic_version\":\"bedrock-2023-05-31\"")
  assert string.contains(invoke, "\"max_tokens\":1024")
  assert string.contains(invoke, "hello")
  assert !string.contains(invoke, "\"stream\"")
}

pub fn the_endpoint_signs_the_body_it_sends_test() -> Nil {
  let body = json.object([#("input", json.object([]))])
  let assert Ok(token_count.Endpoint(url, headers, field, _, absence)) =
    count.endpoint(
      wire.SigV4(sigv4.Credentials("AKIDEXAMPLE", "secret", None)),
      base_url,
      1_700_000_000,
      "anthropic.claude-sonnet-5:0",
      body,
    )
  assert url == base_url <> "/model/anthropic.claude-sonnet-5%3A0/count-tokens"
  assert field == ["inputTokens"]
  assert absence == token_count.NotFound
  let sent = dict.from_list(headers)
  let assert Ok(authorization) = dict.get(sent, "authorization")
  assert string.starts_with(
    authorization,
    "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/",
  )
  assert string.contains(authorization, "/us-east-1/bedrock/aws4_request")
  // The signature covers the exact bytes post_json sends.
  let assert Ok(hash) = dict.get(sent, "x-amz-content-sha256")
  assert hash
    == string.lowercase(
      bit_array.base16_encode(crypto.hash(
        crypto.Sha256,
        bit_array.from_string(json.to_string(body)),
      )),
    )

  let assert Ok(token_count.Endpoint(headers: bearer, ..)) =
    count.endpoint(wire.Bearer("bedrock-key"), base_url, 0, "model-a", body)
  assert dict.get(dict.from_list(bearer), "authorization")
    == Ok("Bearer bedrock-key")
}

pub fn a_mantle_endpoint_has_no_count_operation_test() -> Nil {
  let assert Error(types.Unsupported(_)) =
    count.endpoint(
      wire.Bearer("key"),
      "https://bedrock-mantle.us-east-1.api.aws",
      0,
      "model-a",
      json.object([]),
    )
  Nil
}
