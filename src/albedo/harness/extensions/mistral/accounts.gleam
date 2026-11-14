//// Mistral's bound-profile and plain-profile key selection policies.

import albedo/harness/sdk/credentials
import albedo/harness/sdk/env
import albedo/harness/sdk/key_accounts
import albedo/harness/sdk/key_environment.{type KeyEnvironment}
import albedo/openai_api/catalog
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

const default_endpoint = "https://api.mistral.ai/v1"

const missing =
  "Mistral is not authenticated; run /login to sign in or add a Mistral API key, or set MISTRAL_API_KEY"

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

pub fn select(
  home: String,
  profile: String,
  session: String,
  keys: KeyEnvironment,
) -> Result(key_accounts.Account, String) {
  use settings <- result.try(config(home, profile))
  let source = key_accounts.Profile(home, "mistral", profile, keys)
  let chosen = case settings.bound {
    True -> key_accounts.select(source, session)
    False -> {
      use saved <- result.try(key_accounts.stored(source))
      let endpoint = effective_endpoint(settings.endpoint)
      let saved =
        list.filter(saved, fn(account) {
          let own = key_accounts.endpoint(account)
          own == "" || catalog.root(own) == endpoint
        })
      let selected = list.filter(saved, key_accounts.selected)
      let saved = case selected {
        [] -> saved
        _ -> selected
      }
      use environment <- result.try(key_accounts.environment_accounts(
        source,
        settings.endpoint,
      ))
      let candidates = list.append(saved, environment)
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
    None -> Error(missing)
    Some(account) -> Ok(account)
  }
}

pub fn endpoint(
  home: String,
  profile: String,
  account: key_accounts.Account,
) -> Result(String, String) {
  case key_accounts.endpoint(account) {
    "" -> {
      use settings <- result.map(config(home, profile))
      effective_endpoint(settings.endpoint)
    }
    value -> Ok(base_url(value))
  }
}

fn effective_endpoint(profile: String) -> String {
  case profile {
    "" -> base_url(env.get("MISTRAL_BASE_URL"))
    value -> base_url(value)
  }
}

pub fn base_url(value: String) -> String {
  case catalog.root(string.trim(value)) {
    "" -> default_endpoint
    value -> value
  }
}

pub fn discovery_key(
  home: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> Result(String, String) {
  let saved =
    credentials.keys(home, "mistral")
    |> list.filter(fn(key) {
      key.kind == "key"
      && case key.endpoint {
        None | Some("") -> True
        Some(own) -> catalog.root(own) == endpoint
      }
    })
  let selected = list.filter(saved, fn(key) { key.selected })
  let saved = case selected {
    [] -> saved
    _ -> selected
  }
  list.append(
    list.map(saved, fn(key) { key.value }),
    key_accounts.environment_keys(home, "mistral", "", keys),
  )
  |> list.first
  |> result.replace_error("no Mistral API key")
}

pub fn serves(home: String, endpoint: String) -> Bool {
  let endpoint = base_url(endpoint)
  endpoint == default_endpoint
  || list.any(credentials.profiles(home).entries, fn(profile) {
    profile.provider == "mistral" && base_url(profile.endpoint) == endpoint
  })
}
