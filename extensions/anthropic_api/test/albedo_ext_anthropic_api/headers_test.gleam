//// Per-profile `headers` on the Anthropic API extension: `config.json`
//// decoding. Validation and expansion are tested in `albedo_openai/headers`
//// and at profile resolution in the composition headers test.

import albedo_ext_anthropic_api/extension
import albedo_model as types
import gleam/dict
import gleam/json

pub fn config_decoder_reads_headers_and_defaults_missing_test() -> Nil {
  let raw =
    "{\"imageEdge\":1024,\"uploadImages\":true,\"headers\":{\"x-edgee-session-id\":\"{session_id}\",\"x-edgee-tags\":\"albedo,{session_name}\"}}"
  let assert Ok(config) = json.parse(raw, extension.config_decoder())
  assert config.images.edge == 1024
  assert config.images.upload
  assert dict.get(config.headers, "x-edgee-session-id") == Ok("{session_id}")
  assert dict.get(config.headers, "x-edgee-tags") == Ok("albedo,{session_name}")

  // Missing or null `headers` decodes to an empty dict.
  let assert Ok(missing) = json.parse("{}", extension.config_decoder())
  assert missing.headers == dict.new()
  assert missing.images.edge == types.anthropic_images.max_edge
  assert !missing.images.upload
  let assert Ok(nullable) =
    json.parse("{\"headers\":null}", extension.config_decoder())
  assert nullable.headers == dict.new()
}
