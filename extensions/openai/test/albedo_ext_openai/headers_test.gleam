//// Per-profile headers on the generic OpenAI extension: config decoding of
//// `headers` (the shared validation and expansion live in
//// `albedo_openai/headers` and are tested there).

import albedo_ext_openai/extension
import gleam/dict
import gleam/json

pub fn config_decoder_reads_valid_headers_and_defaults_missing_test() -> Nil {
  let raw =
    "{\"imageEdge\":1024,\"headers\":{\"x-gateway-session-id\":\"{session_id}\",\"x-gateway-tags\":\"albedo,{session_name}\"}}"
  let assert Ok(config) = json.parse(raw, extension.config_decoder())
  assert config.image_edge == 1024
  assert dict.get(config.headers, "x-gateway-session-id") == Ok("{session_id}")
  assert dict.get(config.headers, "x-gateway-tags")
    == Ok("albedo,{session_name}")

  // Missing or null `headers` decodes to an empty dict.
  let assert Ok(missing) = json.parse("{}", extension.config_decoder())
  assert missing.headers == dict.new()
  let assert Ok(nullable) =
    json.parse("{\"headers\":null}", extension.config_decoder())
  assert nullable.headers == dict.new()
}
