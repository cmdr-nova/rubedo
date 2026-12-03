//// Zen's profile/environment credentials, independent of model lane selection.

import albedo_env
import albedo_openai/catalog
import albedo_sdk/credentials
import albedo_sdk/key_accounts
import albedo_sdk/key_environment.{type KeyEnvironment}
import gleam/dynamic/decode
import gleam/option.{None, Some}
import gleam/result
import gleam/string

const default_endpoint = "https://opencode.ai/zen/v1"

pub fn access(
  home: String,
  profile: String,
  session: String,
  keys: KeyEnvironment,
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
  let source = key_accounts.Profile(home, "opencode-zen", profile, keys)
  use selected <- result.map(key_accounts.select_with(
    source,
    session,
    key_accounts.ProfileOnly,
  ))
  let key = case key {
    "" ->
      case selected {
        Some(account) -> key_accounts.key(account)
        None ->
          case environment("OPENCODE_ZEN_API_KEY") {
            "" -> environment("OPENCODE_API_KEY")
            value -> value
          }
      }
    value -> value
  }
  let endpoint = case selected {
    Some(account) if endpoint == "" -> key_accounts.endpoint(account)
    _ -> endpoint
  }
  #(base_url(endpoint), key)
}

fn environment(name: String) -> String {
  albedo_env.get(name) |> string.trim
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
