//// Upgrades saved provider profiles and keys to accounts, once per home.
////
//// Each profile's API key becomes an account in creds.json and the profile
//// names it. A profile's saved `extra-low` effort becomes `minimal`.
//// Alibaba profiles become OpenAI-compatible ones. Profiles from
//// before accounts existed, which reached every key, keep only the keys
//// saved for their own endpoint. config.json's `accountsVersion` marks the
//// upgrade done, and both documents are committed in one settings journal.
////
//// Startup holds the settings lock. The documents stay the untyped JSON maps
//// the settings store reads, so every field this does not touch is written
//// back byte for byte.

import albedo/harness/file_info
import albedo/harness/sdk/credential_store.{type Object}
import albedo/harness/sdk/digest
import albedo/harness/sdk/getenv
import albedo/harness/sdk/key_accounts
import albedo/harness/sdk/profiles
import albedo/harness/sdk/settings_store
import gleam/crypto
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string

const alibaba_url =
  "https://token-plan.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1"

const opencode_url = "https://opencode.ai/inference/go/v1"

/// Migrate `home`'s settings. A home without config.json has nothing to do.
pub fn run(home: String) -> Result(Nil, String) {
  case file_info.read(home <> "/config.json") {
    Error(reason) ->
      case file_info.is(reason, "enoent") {
        True -> Ok(Nil)
        False -> migrate(home)
      }
    Ok(_) -> migrate(home)
  }
}

/// Reads and commits raise settings failures, and malformed documents crash.
/// `guarded` turns both into errors, as the settings store does everywhere.
fn migrate(home: String) -> Result(Nil, String) {
  use <- settings_store.guarded
  let config = settings_store.read(home, "config.json")
  let creds = settings_store.read(home, "creds.json")
  let upgrade = below_two(get_or(config, "accountsVersion", dyn(0)))
  let saved = saved_profiles(config)
  let accounts =
    settings_store.object("accounts", creds)
    |> normalize_opencode
    |> identify_accounts
  let secrets = settings_store.object("providers", creds)
  let #(key_profiles, accounts, remaining) =
    dict.to_list(saved)
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
    |> list.fold(#(saved, accounts, secrets), migrate_key)
  let #(next_profiles, accounts) = case upgrade {
    False -> #(key_profiles, accounts)
    True -> {
      let #(converted, accounts, alibaba_ids) =
        alibaba(saved, key_profiles, accounts, secrets)
      #(
        dict.map_values(converted, fn(name, profile) {
          bind_legacy(name, profile, saved, accounts, secrets, alibaba_ids)
        }),
        accounts,
      )
    }
  }
  let next_profiles =
    dict.map_values(next_profiles, fn(_, profile) { renamed_effort(profile) })
  let next_config =
    put_profiles(config, next_profiles)
    |> dict.insert("accountsVersion", dyn(2))
  let next_secrets =
    dict.filter(remaining, fn(name, _) {
      let profile = get_or(saved, name, dyn(dict.new()))
      !{
        upgrade
        && get_or(object(profile), "extension", dyn("")) == dyn("alibaba")
      }
    })
  let next_creds =
    creds
    |> dict.insert("accounts", dyn(accounts))
    |> dict.insert("providers", dyn(next_secrets))
  case #(next_config, next_creds) == #(config, creds) {
    True -> Nil
    False -> {
      let _ =
        settings_store.commit_group(
          home,
          dict.from_list([
            #("config.json", dyn(next_config)),
            #("creds.json", dyn(next_creds)),
          ]),
        )
      Nil
    }
  }
  Ok(Nil)
}

/// A profile saved with Antigravity's `extra-low` effort, at `minimal`, the
/// name `types.Effort` gives that level.
fn renamed_effort(profile: Dynamic) -> Dynamic {
  case is_map(profile) {
    True ->
      case dict.get(object(profile), "effort") == Ok(dyn("extra-low")) {
        True -> dyn(dict.insert(object(profile), "effort", dyn("minimal")))
        False -> profile
      }
    False -> profile
  }
}

/// The saved profiles: config.json's `providers`, or the whole document as
/// `default` when it predates named profiles.
fn saved_profiles(config: Object) -> Object {
  case dict.get(config, "providers") {
    Ok(found) ->
      case is_map(found) {
        True -> object(found)
        False -> legacy_profile(config)
      }
    Error(Nil) -> legacy_profile(config)
  }
}

fn legacy_profile(config: Object) -> Object {
  case
    list.any(["apiKey", "baseUrl", "model", "extension"], dict.has_key(
      config,
      _,
    ))
  {
    True -> dict.from_list([#("default", dyn(config))])
    False -> dict.new()
  }
}

fn put_profiles(config: Object, saved: Object) -> Object {
  case dict.has_key(config, "providers"), dict.get(saved, "default") {
    True, _ -> dict.insert(config, "providers", dyn(saved))
    False, Ok(profile) -> object(profile)
    False, Error(Nil) -> dict.insert(config, "providers", dyn(saved))
  }
}

fn normalize_opencode(accounts: Object) -> Object {
  case dict.get(accounts, "opencode-go") {
    Error(Nil) -> accounts
    Ok(stored) ->
      credential_store.put_values(
        accounts,
        "opencode-go",
        list.map(legacy_values(stored), normalize_opencode_key),
      )
  }
}

fn normalize_opencode_key(value: Object) -> Object {
  case dict.get(value, "type") == Ok(dyn("oauth")) {
    True -> value
    False -> {
      let key = legacy_key(value)
      case key == dyn("") {
        True -> value
        False ->
          value
          |> dict.drop(["key", "access", "baseUrl"])
          |> dict.insert("type", dyn("key"))
          |> dict.insert("apiKey", key)
          |> dict.insert(
            "endpoint",
            get_or(value, "endpoint", dyn(endpoint(value, "opencode-go"))),
          )
          |> dict.insert("label", get_or(value, "label", dyn("OpenCode Go")))
      }
    }
  }
}

fn identify_accounts(accounts: Object) -> Object {
  list.fold(
    [
      "openai-codex", "anthropic", "google-antigravity", "opencode-go", "openai",
      "anthropic-api",
    ],
    accounts,
    fn(accounts, store) {
      credential_store.put_values(
        accounts,
        store,
        list.map(credential_store.values(accounts, store), identify),
      )
    },
  )
}

/// A value keeps a nonempty account id, or gets a new random one.
fn identify(value: Object) -> Object {
  case dict.get(value, "_albedo_account_id") {
    Ok(id) ->
      case is_binary(id) && byte_size(id) > 0 {
        True -> value
        False -> with_new_id(value)
      }
    Error(Nil) -> with_new_id(value)
  }
}

fn with_new_id(value: Object) -> Object {
  dict.insert(
    value,
    "_albedo_account_id",
    dyn(digest.hex(crypto.strong_random_bytes(16))),
  )
}

type Migration =
  #(Object, Object, Object)

/// A profile of a key provider with a key saves it as an account and names
/// it, and its secret leaves `providers`.
fn migrate_key(state: Migration, entry: #(String, Dynamic)) -> Migration {
  let #(saved, accounts, secrets) = state
  let #(name, profile) = entry
  case is_map(profile) {
    False -> state
    True -> {
      let profile = object(profile)
      let extension =
        get_or(profile, "extension", dyn(profiles.default_extension()))
      let key = profile_key(name, profile, secrets)
      let supported =
        list.contains(
          [dyn("openai"), dyn("opencode-go"), dyn("anthropic-api")],
          extension,
        )
      let endpoint_present =
        extension != dyn("anthropic-api")
        || get_or(profile, "baseUrl", dyn("")) != dyn("")
      case supported && endpoint_present && key != dyn("") {
        False -> state
        True -> {
          let store = text(extension)
          let #(id, accounts) =
            save_key(
              store,
              endpoint(profile, store),
              key,
              name,
              dict.new(),
              accounts,
            )
          let next =
            profile
            |> dict.drop(["apiKey", "accountIds"])
            |> dict.insert("accountId", dyn(id))
          #(
            dict.insert(saved, name, dyn(next)),
            accounts,
            dict.delete(secrets, name),
          )
        }
      }
    }
  }
}

/// The profile's own nonempty key, else the one `providers` keeps for it.
fn profile_key(name: String, profile: Object, secrets: Object) -> Dynamic {
  case dict.get(profile, "apiKey") {
    Ok(key) ->
      case is_binary(key) && byte_size(key) > 0 {
        True -> key
        False -> secret_key(name, secrets)
      }
    Error(Nil) -> secret_key(name, secrets)
  }
}

fn secret_key(name: String, secrets: Object) -> Dynamic {
  get_or(object(get_or(secrets, name, dyn(dict.new()))), "apiKey", dyn(""))
}

fn endpoint(profile: Object, extension: String) -> String {
  case dict.get(profile, "baseUrl") {
    Ok(url) ->
      case is_binary(url) && byte_size(url) > 0 {
        True -> text(url)
        False -> default_endpoint(extension)
      }
    Error(Nil) -> default_endpoint(extension)
  }
}

fn default_endpoint(extension: String) -> String {
  case extension {
    "alibaba" -> alibaba_url
    "opencode-go" -> opencode_url
    "anthropic-api" -> ""
    _ -> "https://api.openai.com/v1"
  }
}

/// The id of the saved key for `endpoint`, saving it under `store` first
/// when it is new.
fn save_key(
  store: String,
  endpoint: String,
  key: Dynamic,
  label: String,
  original: Object,
  accounts: Object,
) -> #(String, Object) {
  let values = credential_store.values(accounts, store)
  let existing =
    list.find(values, fn(value) {
      get_or(value, "endpoint", dyn("")) == dyn(endpoint)
      && get_or(value, "apiKey", dyn("")) == key
    })
  case existing {
    Ok(value) -> #(account_id(value), accounts)
    Error(Nil) -> {
      let value =
        original
        |> dict.drop(["key", "access", "baseUrl"])
        |> dict.insert("type", dyn("key"))
        |> dict.insert("apiKey", key)
        |> dict.insert("endpoint", dyn(endpoint))
        |> dict.insert("label", get_or(original, "label", dyn(label)))
        |> identify
      #(
        account_id(value),
        credential_store.put_values(
          accounts,
          store,
          list.append(values, [value]),
        ),
      )
    }
  }
}

fn account_id(value: Object) -> String {
  let assert Ok(id) = dict.get(value, "_albedo_account_id")
  text(id)
}

fn bind(profile: Object, ids: List(String)) -> Object {
  case list.unique(ids) {
    [] -> profile
    [id] ->
      profile
      |> dict.delete("accountIds")
      |> dict.insert("accountId", dyn(id))
    many ->
      profile
      |> dict.delete("accountId")
      |> dict.insert("accountIds", dyn(many))
  }
}

fn explicit(profile: Object) -> Bool {
  let null = settings_store.null()
  get_or(profile, "accountId", null) != null
  || get_or(profile, "accountIds", null) != null
}

/// The old pools reached every key. Each profile without its own accounts
/// keeps only those saved for its own endpoint.
fn bind_legacy(
  name: String,
  profile: Dynamic,
  originals: Object,
  accounts: Object,
  secrets: Object,
  alibaba_ids: List(String),
) -> Dynamic {
  case is_map(profile) {
    False -> profile
    True -> {
      let profile = object(profile)
      let assert Ok(original) = dict.get(originals, name)
      let original = object(original)
      // An extension that is not a string has no legacy pool.
      let extension =
        get_or(original, "extension", dyn(profiles.default_extension()))
        |> decode.run(decode.string)
        |> result.unwrap("")
      case explicit(original) {
        True -> dyn(profile)
        False -> {
          let ids = case extension {
            "alibaba" -> {
              let here =
                key_accounts.at(
                  endpoint(original, extension),
                  credential_store.values(accounts, "openai"),
                )
                |> list.map(account_id)
              list.filter(alibaba_ids, fn(id) {
                list.contains(here, id) || string.starts_with(id, "env:")
              })
            }
            "opencode-go" -> {
              let own = case profile_key(name, original, secrets) == dyn("") {
                True -> []
                False -> {
                  let assert Ok(id) = dict.get(profile, "accountId")
                  [text(id)]
                }
              }
              let here =
                key_accounts.at(
                  endpoint(original, extension),
                  credential_store.values(accounts, "opencode-go"),
                )
                |> list.map(account_id)
              list.flatten([
                own,
                here,
                env_ids(["OPENCODE_GO_API_KEY", "OPENCODE_API_KEY"]),
              ])
            }
            _ ->
              case profile_key(name, original, secrets) == dyn("") {
                True ->
                  credential_store.values(accounts, rotation_store(extension))
                  |> list.map(account_id)
                False -> []
              }
          }
          case ids {
            [] -> dyn(profile)
            _ -> dyn(bind(dict.drop(profile, ["accountId", "accountIds"]), ids))
          }
        }
      }
    }
  }
}

fn rotation_store(extension: String) -> String {
  case extension {
    "codex" -> "openai-codex"
    "claude" -> "anthropic"
    "antigravity" -> "google-antigravity"
    _ -> "__no_legacy_rotation__"
  }
}

/// Alibaba profiles and saved Alibaba keys become OpenAI-compatible
/// profiles and OpenAI accounts at Alibaba's endpoint. Also answers the
/// ids every Alibaba profile could reach.
fn alibaba(
  originals: Object,
  saved: Object,
  accounts: Object,
  secrets: Object,
) -> #(Object, Object, List(String)) {
  let entries =
    dict.to_list(originals)
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
    |> list.filter_map(fn(entry) {
      case is_map(entry.1) {
        True -> {
          let profile = object(entry.1)
          case dict.get(profile, "extension") == Ok(dyn("alibaba")) {
            True -> Ok(#(entry.0, profile))
            False -> Error(Nil)
          }
        }
        False -> Error(Nil)
      }
    })
  let legacy = legacy_values(get_or(accounts, "alibaba", dyn([])))
  let #(accounts, ids) =
    list.fold(entries, #(accounts, []), fn(state, entry) {
      let #(accounts, ids) = state
      let #(name, profile) = entry
      let key = profile_key(name, profile, secrets)
      case key == dyn("") {
        True -> state
        False -> {
          let #(id, accounts) =
            save_key(
              "openai",
              endpoint(profile, "alibaba"),
              key,
              name,
              dict.new(),
              accounts,
            )
          #(accounts, list.append(ids, [id]))
        }
      }
    })
  let #(accounts, ids) =
    list.fold(legacy, #(accounts, ids), fn(state, value) {
      let #(accounts, ids) = state
      let key = legacy_key(value)
      case key == dyn("") {
        True -> state
        False -> {
          let #(id, accounts) =
            save_key(
              "openai",
              endpoint(value, "alibaba"),
              key,
              "Alibaba",
              value,
              accounts,
            )
          #(accounts, list.append(ids, [id]))
        }
      }
    })
  let converted =
    list.fold(entries, saved, fn(saved, entry) {
      let #(name, profile) = entry
      let next =
        profile
        |> dict.delete("apiKey")
        |> dict.insert("extension", dyn("openai"))
        |> dict.insert("baseUrl", dyn(endpoint(profile, "alibaba")))
        |> dict.insert("protocol", dyn("chat_completions"))
      dict.insert(saved, name, dyn(next))
    })
  #(
    converted,
    dict.delete(accounts, "alibaba"),
    list.append(ids, env_ids(["ALIBABA_API_KEY", "DASHSCOPE_API_KEY"])),
  )
}

/// Saved keys as objects: a bare string is an `apiKey`, anything else
/// that is not an object is empty.
fn legacy_values(values: Dynamic) -> List(Object) {
  case is_list(values) {
    True -> list.map(as_list(values), legacy_value)
    False -> [legacy_value(values)]
  }
}

fn legacy_value(value: Dynamic) -> Object {
  case is_map(value), is_binary(value) {
    True, _ -> object(value)
    False, True -> dict.from_list([#("apiKey", value)])
    False, False -> dict.new()
  }
}

fn legacy_key(value: Object) -> Dynamic {
  get_or(
    value,
    "apiKey",
    get_or(value, "key", get_or(value, "access", dyn(""))),
  )
}

/// `env:NAME` for each variable that is set and not empty.
fn env_ids(names: List(String)) -> List(String) {
  list.filter_map(names, fn(name) {
    case getenv.lookup(name) {
      Some(value) if value != "" -> Ok("env:" <> name)
      _ -> Error(Nil)
    }
  })
}

fn get_or(object: Object, key: String, default: Dynamic) -> Dynamic {
  case dict.get(object, key) {
    Ok(value) -> value
    Error(Nil) -> default
  }
}

/// Whether a saved `accountsVersion` is below 2 in Erlang's term order, where
/// every JSON value that is not a number sorts above the numbers.
fn below_two(version: Dynamic) -> Bool {
  less_than(version, dyn(2))
}

fn dyn(value: a) -> Dynamic {
  settings_store.to_dynamic(value)
}

/// A JSON object. A value that is not one crashes into `guarded`'s
/// "invalid settings", as a malformed document always has.
fn object(value: Dynamic) -> Object {
  let assert True = is_map(value)
  coerce(value)
}

/// A JSON string. Anything else crashes into `guarded`.
fn text(value: Dynamic) -> String {
  let assert True = is_binary(value)
  coerce(value)
}

@external(erlang, "erlang", "<")
fn less_than(left: Dynamic, right: Dynamic) -> Bool

@external(erlang, "erlang", "is_map")
fn is_map(value: Dynamic) -> Bool

@external(erlang, "erlang", "is_list")
fn is_list(value: Dynamic) -> Bool

@external(erlang, "erlang", "is_binary")
fn is_binary(value: Dynamic) -> Bool

@external(erlang, "erlang", "byte_size")
fn byte_size(value: Dynamic) -> Int

@external(erlang, "gleam_stdlib", "identity")
fn as_list(value: Dynamic) -> List(Dynamic)

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: Dynamic) -> a
