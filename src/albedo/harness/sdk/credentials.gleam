//// Credential data recovery and its startup notification.

import albedo/harness/sdk/accounts
import albedo/harness/sdk/digest
import albedo/harness/sdk/key_environment.{type KeyEnvironment}
import albedo/text_scalars
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None}
import gleam/result
import gleam/string

/// Legacy provider identity fingerprint: 16 lowercase hex characters of SHA-256.
/// Hashes the complete string, including empty input. Providers that treat an
/// absent secret as no identity must keep that policy at their call site.
pub fn fingerprint(value: String) -> String {
  digest.sha256(<<value:utf8>>)
  |> digest.hex
  |> text_scalars.take(16)
}

/// A named profile's credential-overlay settings. Missing profiles decode as
/// empty objects; malformed values and unreadable stores return an error.
pub fn profile(
  home: String,
  name: String,
  decoder: decode.Decoder(a),
) -> Result(a, String) {
  use value <- result.try(read_profile(home, name))
  decode.run(value, decoder)
  |> result.replace_error("Provider profile is invalid")
}

@external(erlang, "albedo_credentials", "profile")
fn read_profile(home: String, name: String) -> Result(Dynamic, String)

/// Moves secrets still kept in auth.json, mcp-credentials.json or config.json
/// into creds.json, the old files into backups/ with `stamp` in their names.
/// Returns the files it moved secrets from.
@external(erlang, "albedo_credentials", "migrate")
pub fn migrate(home: String, stamp: String) -> Result(List(String), String)

/// Every client can observe the filenames moved during this daemon's start.
@external(erlang, "albedo_credentials", "migrated")
pub fn migrated() -> List(String)

/// The string field `field` of a stored credential, or `""` when the field
/// is absent or holds something other than a string.
pub fn text(credential: Dynamic, field: String) -> String {
  decode.run(credential, decode.at([field], decode.string))
  |> result.unwrap("")
}

/// A string decoder that reads any non-string value as `""`. Pair it with
/// `decode.optional_field(name, "", lenient_text())` so stored credentials
/// written by older versions still decode.
pub fn lenient_text() -> decode.Decoder(String) {
  decode.one_of(decode.string, [decode.success("")])
}

/// Read-only discovery projections, not accounts selected for inference.
pub type Profile {
  Profile(name: String, provider: String, endpoint: String, key: String)
}

pub type Profiles {
  Profiles(active: String, entries: List(Profile))
}

pub type Key {
  Key(value: String, endpoint: Option(String), kind: String, selected: Bool)
}

/// One credential-overlay config snapshot; malformed entries are not usable.
pub fn profiles(home: String) -> Profiles {
  case read_config(home) {
    Error(_) -> Profiles("", [])
    Ok(saved) -> {
      let active =
        decode.run(saved, decode.at(["active"], decode.string))
        |> result.unwrap("")
      let entries =
        decode.run(
          saved,
          decode.at(["providers"], decode.dict(decode.string, decode.dynamic)),
        )
        |> result.unwrap(dict.new())
        |> dict.to_list
        |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
        |> list.filter_map(fn(entry) {
          decode.run(entry.1, {
            use provider <- decode.optional_field(
              "extension",
              "openai",
              decode.string,
            )
            use endpoint <- decode.optional_field("baseUrl", "", decode.string)
            use key <- decode.optional_field("apiKey", "", decode.string)
            decode.success(Profile(entry.0, provider, endpoint, key))
          })
        })
      Profiles(active, entries)
    }
  }
}

/// Stored keys in file order. Does not select, remember, renew or mark them.
pub fn keys(home: String, store: String) -> List(Key) {
  saved_values(home, store)
  |> list.filter_map(fn(saved) {
    let kind =
      decode.run(saved, decode.at(["type"], decode.string)) |> result.unwrap("")
    let selected =
      decode.run(saved, decode.at(["selected"], decode.bool)) == Ok(True)
    decode.run(saved, {
      use value <- decode.field("apiKey", decode.string)
      use endpoint <- decode.optional_field(
        "endpoint",
        None,
        decode.optional(decode.string),
      )
      decode.success(Key(value, endpoint, kind, selected))
    })
  })
  |> list.filter(fn(key) { key.value != "" })
}

/// A service-owned credentials section, decoded without exposing native maps.
pub fn service(
  home: String,
  section: String,
  decoder: decode.Decoder(a),
) -> Result(a, String) {
  use saved <- result.try(
    read_store(home <> "/creds.json")
    |> result.replace_error("Credential store is unavailable"),
  )
  decode.run(saved, decode.at([section], decoder))
  |> result.replace_error("Service credential is invalid")
}

@external(erlang, "albedo_credentials", "config")
fn read_config(home: String) -> Result(Dynamic, Dynamic)

@external(erlang, "albedo_provider", "saved_values")
fn saved_values(home: String, store: String) -> List(Dynamic)

@external(erlang, "albedo_credentials", "read")
fn read_store(path: String) -> Result(Dynamic, Dynamic)

type NativeStored

/// An immutable credential snapshot, not a revocation lease. Keep it only for
/// the operation consuming the credential; native storage remains authoritative.
pub opaque type Stored(a) {
  Stored(native: NativeStored, value: a)
}

/// Read the decoded value captured in this snapshot, without rereading storage.
/// The value may contain secrets and must not be included in diagnostics.
pub fn value(account: Stored(a)) -> a {
  account.value
}

/// Read saved accounts in `store` under the settings lock and decode each one.
/// Skip accounts the decoder rejects. A missing credential file returns an empty
/// list; an unreadable file or unavailable lock returns an error.
pub fn accounts(
  home: String,
  store: String,
  decoder: decode.Decoder(a),
) -> Result(List(Stored(a)), String) {
  use values <- result.map(stored_accounts(home, store))
  list.filter_map(values, fn(native) { snapshot(native, decoder) })
}

/// Mixed saved OAuth/key candidates plus environment keys. An inline profile
/// key takes precedence. Providers still own binding and candidate policy.
pub fn candidates(
  home: String,
  store: String,
  name: String,
  decoder: decode.Decoder(a),
  keys: KeyEnvironment,
) -> Result(List(Stored(a)), String) {
  use endpoint <- result.try(
    profile(home, name, {
      use endpoint <- decode.optional_field("baseUrl", "", decode.string)
      decode.success(endpoint)
    }),
  )
  candidates_at(home, store, name, endpoint, decoder, keys)
}

/// Read saved and environment candidates using an explicit endpoint.
/// An inline profile key takes precedence. Skip values the decoder rejects.
/// `keys` names the environment variables discovered as candidates.
/// This does not apply profile account binding or choose a session account.
pub fn candidates_at(
  home: String,
  store: String,
  profile: String,
  endpoint: String,
  decoder: decode.Decoder(a),
  keys: KeyEnvironment,
) -> Result(List(Stored(a)), String) {
  use values <- result.map(stored_candidates(
    home,
    store,
    profile,
    endpoint,
    keys,
  ))
  list.filter_map(values, fn(native) { snapshot(native, decoder) })
}

@external(erlang, "albedo_credentials", "stored_candidates")
fn stored_candidates(
  home: String,
  store: String,
  profile: String,
  endpoint: String,
  keys: KeyEnvironment,
) -> Result(List(NativeStored), String)

fn snapshot(
  native: NativeStored,
  decoder: decode.Decoder(a),
) -> Result(Stored(a), String) {
  decode.run(stored_value(native), decoder)
  |> result.map(fn(value) { Stored(native, value) })
  |> result.replace_error("Stored credential is invalid")
}

/// Filter these snapshots through the named profile's account bindings.
/// Return an error when binding cannot be resolved. This does not renew accounts.
pub fn bound(
  home: String,
  profile: String,
  values: List(Stored(a)),
) -> Result(List(Stored(a)), String) {
  use bound <- result.map(stored_bound(
    home,
    profile,
    list.map(values, fn(v) { v.native }),
  ))
  list.filter_map(bound, fn(native) {
    list.find(values, fn(v) { v.native == native })
  })
}

/// Order snapshots by selection, session affinity, and cooldown for `meter`.
/// `identity` supplies the provider's identity for each decoded value. This does
/// not remember a choice or renew a token; limited accounts remain at the end.
pub fn order(
  scope: String,
  values: List(Stored(a)),
  session: String,
  identity: fn(a) -> String,
  meter: Option(String),
) -> List(Stored(a)) {
  stored_order(
    scope,
    list.map(values, fn(v) { #(v.native, v.value) }),
    session,
    identity,
    meter,
  )
  |> list.map(fn(pair) { Stored(pair.0, pair.1) })
}

/// Remember an identity for subsequent ordering in this calling process,
/// scoped by provider store and session. This does not edit saved selection.
pub fn remember(scope: String, session: String, identity: String) -> Nil {
  accounts.remember(scope, session, identity)
}

/// Whether this snapshot carries the saved `selected: true` flag.
pub fn selected(account: Stored(a)) -> Bool {
  stored_selected(account.native)
}

/// Read the snapshot's cooldown deadline in Unix milliseconds for `meter`.
/// This is a captured observation, not a new read of the account store.
pub fn until(account: Stored(a), meter: Option(String)) -> Int {
  stored_until(account.native, meter)
}

/// Read the snapshot's public account ID, or an empty string when absent.
/// This ID is separate from the provider identity used for renewal.
pub fn public_id(account: Stored(a)) -> String {
  stored_public_id(account.native)
}

/// Rereads and renews in the lock-owning process. The callback must recheck
/// freshness and material before contacting the provider. Only encoded fields
/// are merged; unknown metadata and the stored list/object shape survive.
/// Only saved accounts are supported, not inline or environment candidates.
pub fn renew(
  account: Stored(a),
  decoder: decode.Decoder(a),
  identity: fn(a) -> String,
  encode_patch: fn(a) -> json.Json,
  update: fn(a) -> Result(a, String),
) -> Result(Stored(a), String) {
  use native <- result.try(
    stored_renew(
      account.native,
      fn(raw) {
        decode.run(raw, decoder)
        |> result.map(identity)
        |> result.replace_error("Stored credential is invalid")
      },
      fn(raw) {
        use current <- result.try(
          decode.run(raw, decoder)
          |> result.replace_error("Stored credential is invalid"),
        )
        use updated <- result.map(update(current))
        json.to_string(encode_patch(updated))
      },
    ),
  )
  snapshot(native, decoder)
}

/// Reread a saved account without acquiring the settings lock, for a renewal
/// busy fallback. Match both its public ID, when present, and `identity`.
/// Return an error if it changed or cannot be decoded. Only saved accounts
/// are supported, not inline profile keys or environment candidates.
pub fn reread(
  account: Stored(a),
  decoder: decode.Decoder(a),
  identity: fn(a) -> String,
) -> Result(Stored(a), String) {
  use native <- result.try(
    stored_reread(account.native, fn(raw) {
      decode.run(raw, decoder)
      |> result.map(identity)
      |> result.replace_error("Stored credential is invalid")
    }),
  )
  snapshot(native, decoder)
}

/// Record a cooldown until Unix milliseconds `until` for the exact credential
/// material captured by this snapshot. Saved accounts support per-meter marks;
/// inline and environment keys use marks kept for this daemon's lifetime.
/// A replaced or unavailable credential returns an error.
pub fn mark(
  account: Stored(a),
  until: Int,
  meter: Option(String),
) -> Result(Nil, String) {
  stored_mark(account.native, until, meter)
}

/// Set a matching saved account's expiry to zero under the settings lock.
/// Return an error if its credential material changed or storage is unavailable.
/// Inline and environment snapshots are unchanged and return success.
pub fn expire(account: Stored(a)) -> Result(Nil, String) {
  stored_expire(account.native)
}

@external(erlang, "albedo_credentials", "stored_accounts")
fn stored_accounts(
  home: String,
  store: String,
) -> Result(List(NativeStored), String)

@external(erlang, "albedo_credentials", "stored_value")
fn stored_value(account: NativeStored) -> Dynamic

@external(erlang, "albedo_credentials", "stored_bound")
fn stored_bound(
  home: String,
  profile: String,
  values: List(NativeStored),
) -> Result(List(NativeStored), String)

@external(erlang, "albedo_credentials", "stored_order")
fn stored_order(
  scope: String,
  values: List(#(NativeStored, a)),
  session: String,
  identity: fn(a) -> String,
  meter: Option(String),
) -> List(#(NativeStored, a))

@external(erlang, "albedo_credentials", "stored_selected")
fn stored_selected(account: NativeStored) -> Bool

@external(erlang, "albedo_credentials", "stored_until")
fn stored_until(account: NativeStored, meter: Option(String)) -> Int

@external(erlang, "albedo_credentials", "stored_public_id")
fn stored_public_id(account: NativeStored) -> String

@external(erlang, "albedo_credentials", "stored_renew")
fn stored_renew(
  account: NativeStored,
  identity: fn(Dynamic) -> Result(String, String),
  update: fn(Dynamic) -> Result(String, String),
) -> Result(NativeStored, String)

@external(erlang, "albedo_credentials", "stored_reread")
fn stored_reread(
  account: NativeStored,
  identity: fn(Dynamic) -> Result(String, String),
) -> Result(NativeStored, String)

@external(erlang, "albedo_credentials", "stored_mark")
fn stored_mark(
  account: NativeStored,
  until: Int,
  meter: Option(String),
) -> Result(Nil, String)

@external(erlang, "albedo_credentials", "stored_expire")
fn stored_expire(account: NativeStored) -> Result(Nil, String)
