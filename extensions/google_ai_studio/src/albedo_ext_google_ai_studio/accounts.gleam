//// Google AI Studio's endpoint-associated API key selection policy.

import albedo_openai/catalog
import albedo_sdk/credentials
import albedo_sdk/key_accounts
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/profiles
import gleam/bool
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const default_endpoint = "https://generativelanguage.googleapis.com/v1beta"

const environment_variables = ["GOOGLE_API_KEY", "GEMINI_API_KEY"]

const provider_name = "google-ai-studio"

const missing =
  "Google AI Studio is not authenticated; add an API key in /login, or set GOOGLE_API_KEY or GEMINI_API_KEY"

const missing_custom =
  "Google AI Studio is not authenticated; add an API key for this endpoint in /login or bind this profile to an account"

type Config {
  Config(endpoint: String, bound: Bool)
}

fn config(home: String, profile: String) -> Result(Config, String) {
  credentials.profile(home, profile, {
    use endpoint <- decode.optional_field("baseUrl", "", decode.string)
    use key <- decode.optional_field("apiKey", "", decode.string)
    use id <- decode.optional_field(
      "accountId",
      None,
      decode.optional(decode.dynamic),
    )
    use ids <- decode.optional_field(
      "accountIds",
      None,
      decode.optional(decode.dynamic),
    )
    decode.success(Config(endpoint, key != "" || id != None || ids != None))
  })
}

/// Explicit profile bindings use the SDK contract. An unbound profile may use
/// a saved key for its endpoint, with saved selections before environment keys.
pub fn select(
  home: String,
  profile: String,
  session: String,
  keys: KeyEnvironment,
) -> Result(key_accounts.Account, String) {
  use settings <- result.try(config(home, profile))
  let source = key_accounts.Profile(home, provider_name, profile, keys)
  let endpoint = base_url(settings.endpoint)
  let chosen = case settings.bound {
    True -> key_accounts.select(source, session)
    False -> {
      use saved <- result.try(key_accounts.stored(source))
      let saved =
        list.filter(saved, fn(account) {
          base_url(key_accounts.endpoint(account)) == endpoint
        })
      let selected = list.filter(saved, key_accounts.selected)
      let saved = case selected {
        [] -> saved
        _ -> selected
      }
      let automatic = case endpoint == default_endpoint {
        True -> environment(source)
        False -> []
      }
      let candidates = list.append(saved, automatic)
      let available =
        list.filter(candidates, fn(account) { !key_accounts.limited(account) })
      let chosen =
        list.first(list.append(available, candidates)) |> option.from_result
      case chosen {
        Some(account) -> key_accounts.remember(account, session)
        None -> Nil
      }
      Ok(chosen)
    }
  }
  use chosen <- result.try(chosen)
  case chosen {
    None if endpoint == default_endpoint -> Error(missing)
    None -> Error(missing_custom)
    Some(account) -> Ok(account)
  }
}

/// A saved account keeps its endpoint. Inline and endpoint-free accounts use
/// the profile's override, or the native Gemini Developer API root.
pub fn endpoint(
  home: String,
  profile: String,
  account: key_accounts.Account,
) -> Result(String, String) {
  case key_accounts.endpoint(account) {
    "" -> {
      use settings <- result.map(config(home, profile))
      base_url(settings.endpoint)
    }
    value -> Ok(base_url(value))
  }
}

/// Shared discovery is endpoint-scoped, not provider-scoped. Blank and
/// custom URLs must not advertise Google's keys to other providers.
pub fn environment_names(endpoint: String) -> List(String) {
  case catalog.root(string.trim(endpoint)) == default_endpoint {
    True -> environment_variables
    False -> []
  }
}

pub fn base_url(value: String) -> String {
  case catalog.root(string.trim(value)) {
    "" -> default_endpoint
    value -> value
  }
}

/// A picker endpoint is not authorization to send a provider-wide key there.
/// Only a key saved to that custom root, or inline on a matching profile, can
/// discover it. Process environment keys stay at the native root.
pub fn discovery_key(
  home: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> Option(String) {
  use <- bool.guard(!profiles.valid_key_endpoint(endpoint), None)
  let configured = matching_profiles(home, endpoint)
  let saved =
    credentials.keys(home, provider_name)
    |> list.filter(fn(key) {
      key.kind == "key"
      && usable_key(key.value)
      && base_url(option.unwrap(key.endpoint, "")) == endpoint
    })
  let inline = list.find(configured, fn(profile) { usable_key(profile.key) })
  case inline {
    Ok(profile) -> Some(profile.key)
    Error(Nil) ->
      case list.find(saved, fn(key) { key.selected }), saved {
        Ok(key), _ | _, [key, ..] -> Some(key.value)
        _, [] if endpoint == default_endpoint -> {
          environment(key_accounts.Profile(home, provider_name, "", keys))
          |> list.find(fn(account) { usable_key(key_accounts.key(account)) })
          |> result.map(key_accounts.key)
          |> option.from_result
        }
        _, [] -> None
      }
  }
}

pub fn serves(home: String, endpoint: String) -> Bool {
  endpoint == default_endpoint || matching_profiles(home, endpoint) != []
}

fn matching_profiles(
  home: String,
  endpoint: String,
) -> List(credentials.Profile) {
  credentials.profiles(home).entries
  |> list.filter(fn(profile) {
    profile.provider == provider_name && base_url(profile.endpoint) == endpoint
  })
}

fn usable_key(key: String) -> Bool {
  key != "" && profiles.valid_api_key(key)
}

/// Google's native precedence is GOOGLE_API_KEY before GEMINI_API_KEY. Keep
/// that provider policy out of the SDK's shared, name-sorted account projection.
fn environment(profile: key_accounts.Profile) -> List(key_accounts.Account) {
  list.filter_map(environment_variables, fn(variable) {
    key_accounts.environment(profile, variable) |> option.to_result(Nil)
  })
}
