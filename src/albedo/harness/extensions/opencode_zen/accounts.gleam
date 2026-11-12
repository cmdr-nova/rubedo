//// Zen's profile/environment credentials, independent of model lane selection.

import albedo/harness/sdk/credentials
import albedo/harness/sdk/env
import albedo/openai_api/catalog
import gleam/dynamic/decode
import gleam/result
import gleam/string

const default_endpoint = "https://opencode.ai/zen/v1"

pub fn access(
  home: String,
  profile: String,
) -> Result(#(String, String), String) {
  use #(endpoint, key) <- result.try(
    credentials.profile(home, profile, {
      use endpoint <- decode.optional_field("baseUrl", "", decode.string)
      use key <- decode.optional_field("apiKey", "", decode.string)
      decode.success(#(endpoint, key))
    }),
  )
  let endpoint = case endpoint {
    "" -> environment("OPENCODE_ZEN_BASE_URL")
    value -> value
  }
  let key = case key {
    "" ->
      case environment("OPENCODE_ZEN_API_KEY") {
        "" -> environment("OPENCODE_API_KEY")
        value -> value
      }
    value -> value
  }
  Ok(#(base_url(endpoint), key))
}

fn environment(name: String) -> String {
  env.get(name) |> string.trim
}

fn base_url(value: String) -> String {
  case value {
    "" -> default_endpoint
    _ ->
      case catalog.root(value) {
        "https://opencode.ai/inference/openai/v1"
        | "https://opencode.ai/inference/openai" -> default_endpoint
        value -> value
      }
  }
}
