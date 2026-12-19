//// OpenAI-compatible account selection and catalog discovery.
////
//// Explicit bindings, inline keys, and matching environment variables always
//// win. Unbound profiles pointing at a custom endpoint (hosts other than
//// `api.openai.com` and `chatgpt.com`) fall back to an anonymous connection
//// with no `Authorization` header. Catalog discovery may also be anonymous
//// and never selects a session account.

import albedo_openai/catalog
import albedo_sdk/credentials
import albedo_sdk/key_accounts
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/profiles as configuration
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

const missing_key = "No API key for this profile; add a key in /login"

type KeylessCandidate {
  KeylessCandidate(
    base_url: String,
    api_key: Option(String),
    account_id: Option(String),
    account_ids: Option(List(Dynamic)),
  )
}

/// Select the session's account for an OpenAI-compatible profile. Returns an
/// anonymous snapshot when the profile has no bound account, inline key, or
/// matching environment variable and targets a custom endpoint.
pub fn select(
  profile: key_accounts.Profile,
  session: String,
) -> Result(key_accounts.Account, String) {
  use selected <- result.try(key_accounts.select_with(
    profile,
    session,
    key_accounts.ProfileOnly,
  ))
  case selected {
    Some(account) -> Ok(account)
    None -> keyless_account(profile)
  }
}

fn keyless_account(
  profile: key_accounts.Profile,
) -> Result(key_accounts.Account, String) {
  use candidate <- result.try(
    configuration.settings(profile.home, profile.name, keyless_decoder())
    |> result.replace_error(missing_key),
  )
  let endpoint = string.trim(candidate.base_url)
  let has_binding =
    option.is_some(candidate.account_id)
    || option.is_some(candidate.account_ids)
    || has_inline_key(candidate.api_key)
  use <- bool.guard(
    when: has_binding
      || !configuration.valid_key_endpoint(endpoint)
      || requires_key(endpoint),
    return: Error(missing_key),
  )
  Ok(key_accounts.anonymous(profile, endpoint))
}

fn has_inline_key(api_key: Option(String)) -> Bool {
  case api_key {
    Some(key) -> key != ""
    None -> False
  }
}

fn keyless_decoder() -> decode.Decoder(KeylessCandidate) {
  use base_url <- decode.optional_field("baseUrl", "", decode.string)
  use api_key <- decode.optional_field(
    "apiKey",
    None,
    decode.optional(decode.string),
  )
  use account_id <- decode.optional_field(
    "accountId",
    None,
    decode.optional(decode.string),
  )
  use account_ids <- decode.optional_field(
    "accountIds",
    None,
    decode.optional(decode.list(decode.dynamic)),
  )
  decode.success(KeylessCandidate(
    base_url: base_url,
    api_key: api_key,
    account_id: account_id,
    account_ids: account_ids,
  ))
}

fn requires_key(endpoint: String) -> Bool {
  let host =
    uri.parse(endpoint)
    |> result.map(fn(parsed) { option.unwrap(parsed.host, "") })
    |> result.unwrap("")
    |> string.lowercase
  case host {
    "api.openai.com" | "chatgpt.com" -> True
    _ -> False
  }
}

pub fn discovery_key(
  home: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> String {
  let profiles =
    credentials.profiles(home).entries
    |> list.filter(fn(profile) {
      profile.provider == "openai"
      && catalog.root(profile.endpoint) == endpoint
      && profile.key != ""
    })
    |> list.map(fn(profile) { profile.key })
  let saved =
    credentials.keys(home, "openai")
    |> list.filter(fn(key) {
      case key.endpoint {
        Some(own) -> catalog.root(own) == endpoint
        _ -> False
      }
    })
    |> list.map(fn(key) { key.value })
  list.flatten([
    profiles,
    saved,
    key_accounts.environment_keys(home, "openai", endpoint, keys),
  ])
  |> list.first
  |> result.unwrap("")
}
