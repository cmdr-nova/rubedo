//// Catalog discovery may be anonymous and never selects a session account.

import albedo/harness/sdk/credentials
import albedo/harness/sdk/key_accounts
import albedo/harness/sdk/key_environment.{type KeyEnvironment}
import albedo/openai_api/catalog
import gleam/list
import gleam/option.{Some}
import gleam/result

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
