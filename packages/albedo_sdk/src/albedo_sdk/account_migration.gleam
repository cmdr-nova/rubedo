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

import albedo_bytes/digest
import albedo_env
import albedo_file/info as file_info
import albedo_sdk/credential_store.{type Object}
import albedo_sdk/key_accounts
import albedo_sdk/profiles
import albedo_sdk/settings_store
import gleam/bool
import gleam/crypto
import gleam/dict.{type Dict}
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
    Error(file_info.Missing) -> Ok(Nil)
    Error(file_info.Unreadable(_)) -> migrate(home)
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
  use #(key_profiles, accounts, remaining) <- result.try(
    dict.to_list(saved)
    |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
    |> list.try_fold(#(saved, accounts, secrets), migrate_key),
  )
  use #(next_profiles, accounts) <- result.try(case upgrade {
    False -> Ok(#(key_profiles, accounts))
    True -> {
      use #(converted, accounts, alibaba_ids) <- result.try(alibaba(
        saved,
        key_profiles,
        accounts,
        secrets,
      ))
      use bound <- result.map(
        try_map_values(converted, fn(name, profile) {
          bind_legacy(name, profile, saved, accounts, secrets, alibaba_ids)
        }),
      )
      #(bound, accounts)
    }
  })
  let next_profiles =
    dict.map_values(next_profiles, fn(_, profile) { renamed_effort(profile) })
  use updated_config <- result.try(put_profiles(config, next_profiles))
  let next_config = dict.insert(updated_config, "accountsVersion", dyn(2))
  use next_secrets <- result.try(filter_remaining_secrets(
    remaining,
    saved,
    upgrade,
  ))
  let next_creds =
    creds
    |> dict.insert("accounts", dyn(accounts))
    |> dict.insert("providers", dyn(next_secrets))
  case #(next_config, next_creds) == #(config, creds) {
    True -> Nil
    False ->
      settings_store.commit_group(
        home,
        dict.from_list([
          #("config.json", dyn(next_config)),
          #("creds.json", dyn(next_creds)),
        ]),
      )
  }
  Ok(Nil)
}

fn filter_remaining_secrets(
  remaining: Object,
  saved: Object,
  upgrade: Bool,
) -> Result(Object, String) {
  use <- bool.guard(when: !upgrade, return: Ok(remaining))
  dict.to_list(remaining)
  |> list.try_fold(dict.new(), fn(acc, entry) {
    let #(name, secret) = entry
    let profile = get_or(saved, name, dyn(dict.new()))
    use fields <- result.map(object(profile))
    case get_or(fields, "extension", dyn("")) == dyn("alibaba") {
      True -> acc
      False -> dict.insert(acc, name, secret)
    }
  })
}

fn try_map_values(
  entries: Dict(key, value),
  transform: fn(key, value) -> Result(mapped, error),
) -> Result(Dict(key, mapped), error) {
  dict.to_list(entries)
  |> list.try_fold(dict.new(), fn(acc, entry) {
    let #(key, value) = entry
    use mapped <- result.map(transform(key, value))
    dict.insert(acc, key, mapped)
  })
}

/// A profile saved with Antigravity's `extra-low` effort, at `minimal`, the
/// name `types.Effort` gives that level.
fn renamed_effort(profile: Dynamic) -> Dynamic {
  use <- bool.guard(when: !is_map(profile), return: profile)
  case object(profile) {
    Ok(fields) ->
      case dict.get(fields, "effort") == Ok(dyn("extra-low")) {
        True -> dyn(dict.insert(fields, "effort", dyn("minimal")))
        False -> profile
      }
    Error(_) -> profile
  }
}

/// The saved profiles: config.json's `providers`, or the whole document as
/// `default` when it predates named profiles.
fn saved_profiles(config: Object) -> Object {
  case dict.get(config, "providers") {
    Ok(found) ->
      case is_map(found), object(found) {
        True, Ok(fields) -> fields
        _, _ -> legacy_profile(config)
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

fn put_profiles(config: Object, saved: Object) -> Result(Object, String) {
  case dict.has_key(config, "providers"), dict.get(saved, "default") {
    True, _ -> Ok(dict.insert(config, "providers", dyn(saved)))
    False, Ok(profile) -> object(profile)
    False, Error(Nil) -> Ok(dict.insert(config, "providers", dyn(saved)))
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
  use <- bool.guard(
    when: dict.get(value, "type") == Ok(dyn("oauth")),
    return: value,
  )
  let key = legacy_key(value)
  use <- bool.guard(when: key == dyn(""), return: value)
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
fn migrate_key(
  state: Migration,
  entry: #(String, Dynamic),
) -> Result(Migration, String) {
  let #(saved, accounts, secrets) = state
  let #(name, profile) = entry
  use <- bool.guard(when: !is_map(profile), return: Ok(state))
  use profile <- result.try(object(profile))
  let extension =
    get_or(profile, "extension", dyn(profiles.default_extension()))
  use key <- result.try(profile_key(name, profile, secrets))
  let supported =
    list.contains(
      [dyn("openai"), dyn("opencode-go"), dyn("anthropic-api")],
      extension,
    )
  let endpoint_present =
    extension != dyn("anthropic-api")
    || get_or(profile, "baseUrl", dyn("")) != dyn("")
  use <- bool.guard(
    when: !supported || !endpoint_present || key == dyn(""),
    return: Ok(state),
  )
  use store <- result.try(text(extension))
  use #(id, accounts) <- result.map(save_key(
    store,
    endpoint(profile, store),
    key,
    name,
    dict.new(),
    accounts,
  ))
  let next =
    profile
    |> dict.drop(["apiKey", "accountIds"])
    |> dict.insert("accountId", dyn(id))
  #(dict.insert(saved, name, dyn(next)), accounts, dict.delete(secrets, name))
}

/// The profile's own nonempty key, else the one `providers` keeps for it.
fn profile_key(
  name: String,
  profile: Object,
  secrets: Object,
) -> Result(Dynamic, String) {
  case dict.get(profile, "apiKey") {
    Ok(key) ->
      case is_binary(key) && byte_size(key) > 0 {
        True -> Ok(key)
        False -> secret_key(name, secrets)
      }
    Error(Nil) -> secret_key(name, secrets)
  }
}

fn secret_key(name: String, secrets: Object) -> Result(Dynamic, String) {
  use entry <- result.map(object(get_or(secrets, name, dyn(dict.new()))))
  get_or(entry, "apiKey", dyn(""))
}

fn endpoint(profile: Object, extension: String) -> String {
  case dict.get(profile, "baseUrl") {
    Ok(url) ->
      case is_binary(url) && byte_size(url) > 0, text(url) {
        True, Ok(base_url) -> base_url
        _, _ -> default_endpoint(extension)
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
) -> Result(#(String, Object), String) {
  let values = credential_store.values(accounts, store)
  let existing =
    list.find(values, fn(value) {
      get_or(value, "endpoint", dyn("")) == dyn(endpoint)
      && get_or(value, "apiKey", dyn("")) == key
    })
  case existing {
    Ok(value) -> {
      use id <- result.map(account_id(value))
      #(id, accounts)
    }
    Error(Nil) -> {
      let value =
        original
        |> dict.drop(["key", "access", "baseUrl"])
        |> dict.insert("type", dyn("key"))
        |> dict.insert("apiKey", key)
        |> dict.insert("endpoint", dyn(endpoint))
        |> dict.insert("label", get_or(original, "label", dyn(label)))
        |> identify
      use id <- result.map(account_id(value))
      #(
        id,
        credential_store.put_values(
          accounts,
          store,
          list.append(values, [value]),
        ),
      )
    }
  }
}

fn account_id(value: Object) -> Result(String, String) {
  dict.get(value, "_albedo_account_id")
  |> result.replace_error("invalid settings")
  |> result.try(text)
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
) -> Result(Dynamic, String) {
  use <- bool.guard(when: !is_map(profile), return: Ok(profile))
  use profile <- result.try(object(profile))
  use original_value <- result.try(
    dict.get(originals, name) |> result.replace_error("invalid settings"),
  )
  use original <- result.try(object(original_value))
  // An extension that is not a string has no legacy pool.
  let extension =
    get_or(original, "extension", dyn(profiles.default_extension()))
    |> decode.run(decode.string)
    |> result.unwrap("")
  use <- bool.guard(when: explicit(original), return: Ok(dyn(profile)))
  use ids <- result.map(legacy_pool_ids(
    name,
    extension,
    profile,
    original,
    accounts,
    secrets,
    alibaba_ids,
  ))
  case ids {
    [] -> dyn(profile)
    _ -> dyn(bind(dict.drop(profile, ["accountId", "accountIds"]), ids))
  }
}

fn legacy_pool_ids(
  name: String,
  extension: String,
  profile: Object,
  original: Object,
  accounts: Object,
  secrets: Object,
  alibaba_ids: List(String),
) -> Result(List(String), String) {
  case extension {
    "alibaba" -> {
      use here <- result.map(
        key_accounts.at(
          endpoint(original, extension),
          credential_store.values(accounts, "openai"),
        )
        |> list.try_map(account_id),
      )
      list.filter(alibaba_ids, fn(id) {
        list.contains(here, id) || string.starts_with(id, "env:")
      })
    }
    "opencode-go" -> {
      use key <- result.try(profile_key(name, original, secrets))
      use own <- result.try(case key == dyn("") {
        True -> Ok([])
        False ->
          dict.get(profile, "accountId")
          |> result.replace_error("invalid settings")
          |> result.try(text)
          |> result.map(fn(id) { [id] })
      })
      use here <- result.map(
        key_accounts.at(
          endpoint(original, extension),
          credential_store.values(accounts, "opencode-go"),
        )
        |> list.try_map(account_id),
      )
      list.flatten([
        own,
        here,
        env_ids(["OPENCODE_GO_API_KEY", "OPENCODE_API_KEY"]),
      ])
    }
    _ -> {
      use key <- result.try(profile_key(name, original, secrets))
      use <- bool.guard(when: key != dyn(""), return: Ok([]))
      credential_store.values(accounts, rotation_store(extension))
      |> list.try_map(account_id)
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
) -> Result(#(Object, Object, List(String)), String) {
  let entries =
    dict.to_list(originals)
    |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
    |> list.filter_map(fn(entry) {
      case is_map(entry.1), object(entry.1) {
        True, Ok(profile) ->
          case dict.get(profile, "extension") == Ok(dyn("alibaba")) {
            True -> Ok(#(entry.0, profile))
            False -> Error(Nil)
          }
        _, _ -> Error(Nil)
      }
    })
  let legacy = legacy_values(get_or(accounts, "alibaba", dyn([])))
  use #(accounts, ids) <- result.try(
    list.try_fold(entries, #(accounts, []), fn(state, entry) {
      let #(accounts, ids) = state
      let #(name, profile) = entry
      use key <- result.try(profile_key(name, profile, secrets))
      use <- bool.guard(when: key == dyn(""), return: Ok(state))
      use #(id, accounts) <- result.map(save_key(
        "openai",
        endpoint(profile, "alibaba"),
        key,
        name,
        dict.new(),
        accounts,
      ))
      #(accounts, list.append(ids, [id]))
    }),
  )
  use #(accounts, ids) <- result.map(
    list.try_fold(legacy, #(accounts, ids), fn(state, value) {
      let #(accounts, ids) = state
      let key = legacy_key(value)
      use <- bool.guard(when: key == dyn(""), return: Ok(state))
      use #(id, accounts) <- result.map(save_key(
        "openai",
        endpoint(value, "alibaba"),
        key,
        "Alibaba",
        value,
        accounts,
      ))
      #(accounts, list.append(ids, [id]))
    }),
  )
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
  case decode.run(values, decode.list(decode.dynamic)) {
    Ok(items) -> list.map(items, legacy_value)
    Error(_) -> [legacy_value(values)]
  }
}

fn legacy_value(value: Dynamic) -> Object {
  case is_map(value), is_binary(value) {
    True, _ -> object(value) |> result.unwrap(dict.new())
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
    case albedo_env.lookup(name) {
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

/// A JSON object. A value that is not one reports "invalid settings".
fn object(value: Dynamic) -> Result(Object, String) {
  decode.run(value, decode.dict(decode.string, decode.dynamic))
  |> result.replace_error("invalid settings")
}

/// A JSON string. Anything else reports "invalid settings".
fn text(value: Dynamic) -> Result(String, String) {
  decode.run(value, decode.string)
  |> result.replace_error("invalid settings")
}

@external(erlang, "erlang", "<")
fn less_than(left: Dynamic, right: Dynamic) -> Bool

@external(erlang, "erlang", "is_map")
fn is_map(value: Dynamic) -> Bool

@external(erlang, "erlang", "is_binary")
fn is_binary(value: Dynamic) -> Bool

@external(erlang, "erlang", "byte_size")
fn byte_size(value: Dynamic) -> Int
