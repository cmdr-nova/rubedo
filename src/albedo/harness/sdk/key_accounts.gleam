//// Typed snapshots of profile-bound key credentials. Rotation remains owned by
//// rotation.Pool; snapshots only select and record the account actually used.

import albedo/clock
import albedo/harness/sdk/extension
import albedo/harness/sdk/rotation
import albedo/openai_api/types
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Profile {
  Profile(home: String, store: String, name: String)
}

type NativeAccount

pub opaque type Account {
  Account(
    profile: Profile,
    native: NativeAccount,
    identity: String,
    endpoint: String,
    key: String,
    label: String,
  )
}

/// One request's credential snapshot and effective transport configuration.
pub type Connection {
  Connection(account: Account, client: types.Client)
}

/// Key-backed rotation. Providers supply selection, client policy and the wire
/// send; the SDK keeps attribution, cooldowns and transport identity together.
pub fn pool(
  select: fn() -> Result(Account, String),
  connect: fn(Account) -> Result(types.Client, String),
  stream: fn(types.Client, types.Request, fn(types.Event) -> types.Control) ->
    Result(types.Turn, types.Error),
) -> rotation.Pool(Connection) {
  rotation.Pool(
    current: fn() {
      use account <- result.try(select())
      use client <- result.map(connect(account))
      Connection(account, client)
    },
    mark: fn(connection, body) {
      let limit = case rotation.key_lasting(body) {
        True -> rotation.Lasting
        False -> rotation.Brief
      }
      mark_limited(connection.account, limit) |> rotation.mark_limit
    },
    same: fn(a, b) {
      a.client.base_url == b.client.base_url
      && a.client.api_key == b.client.api_key
    },
    stream: fn(connection, request, on_event) {
      stream(connection.client, request, on_event)
    },
    reject: fn(_) { Nil },
  )
}

/// Uses the same snapshot for the stream and its displayed account label.
pub fn upstream(
  pool: rotation.Pool(Connection),
  first: Connection,
  explain: fn(types.Error) -> Option(String),
) -> extension.Upstream {
  rotation.upstream(
    first.client.base_url,
    first.client.protocol,
    pool,
    first,
    fn(_, error) { explain(error) },
    fn(connection) { label(connection.account) },
    types.any_images,
  )
}

/// Selects the current connection before checking provider-owned Fast mode policy.
/// Selection failures are unknown support, not evidence that a mode is unavailable.
pub fn fast_mode(
  pool: rotation.Pool(Connection),
  selection_error_prefix prefix: String,
  inspect inspect: fn(Connection) -> extension.FastMode,
) -> extension.FastMode {
  case pool.current() {
    Error(reason) -> extension.FastUnknown(prefix <> reason)
    Ok(connection) -> inspect(connection)
  }
}

/// Resolve profile-bound key candidates as immutable snapshots, without
/// selecting one for a session. Configuration and decoding failures return errors.
pub fn resolve(profile: Profile) -> Result(List(Account), String) {
  use values <- result.try(resolve_native(
    profile.home,
    profile.store,
    profile.name,
  ))
  list.try_map(values, fn(value) { snapshot(profile, value) })
}

/// Resolve and order candidates for a session, then remember the first
/// account in this calling process. Return `None` when there are no candidates.
/// Limited accounts remain candidates after available accounts.
pub fn select(
  profile: Profile,
  session: String,
) -> Result(Option(Account), String) {
  use values <- result.try(resolve_native(
    profile.home,
    profile.store,
    profile.name,
  ))
  case order(profile.store, values, session, native_identity) {
    [] -> Ok(None)
    [value, ..] -> {
      use account <- result.try(snapshot(profile, value))
      remember_native(profile.store, session, account.identity)
      Ok(Some(account))
    }
  }
}

fn snapshot(
  profile: Profile,
  native: NativeAccount,
) -> Result(Account, String) {
  use fields <- result.try(fields(native))
  let #(identity, endpoint, key, label) = fields
  Ok(Account(profile, native, identity, endpoint, key, label))
}

/// Stored key snapshots for provider-owned candidate policy, without selection.
pub fn stored(profile: Profile) -> Result(List(Account), String) {
  use values <- result.try(stored_native(profile.home, profile.store))
  list.try_map(values, fn(value) { snapshot(profile, value) })
}

/// Environment candidates retain catalog discovery and their original values.
pub fn environment_accounts(
  profile: Profile,
  endpoint: String,
) -> Result(List(Account), String) {
  let values =
    environment_accounts_native(profile.home, profile.store, endpoint)
  list.try_map(values, fn(value) { snapshot(profile, value) })
}

/// Discovery reads the environment without acquiring session affinity.
pub fn environment_keys(
  home: String,
  store: String,
  endpoint: String,
) -> List(String) {
  environment_accounts_native(home, store, endpoint)
  |> list.filter_map(fn(value) {
    fields(value) |> result.map(fn(fields) { fields.2 })
  })
}

/// Whether this snapshot carries the user's saved selection flag.
pub fn selected(account: Account) -> Bool {
  selected_native(account.native)
}

/// Whether the snapshot's captured cooldown is still active at the current
/// Unix millisecond time. This does not reread stored account metadata.
pub fn limited(account: Account) -> Bool {
  limited_native(account.native, clock.system_ms())
}

/// Records provider-owned selection in the calling process, like select.
pub fn remember(account: Account, session: String) -> Nil {
  remember_native(account.profile.store, session, account.identity)
}

/// The endpoint captured with this account. Providers still apply their own
/// transport defaults and endpoint policy when constructing a client.
pub fn endpoint(account: Account) -> String {
  account.endpoint
}

/// The secret API key captured with this account. Do not expose it in logs
/// or use a later account selection to attribute this request.
pub fn key(account: Account) -> String {
  account.key
}

/// The display label captured with this account for request attribution.
pub fn label(account: Account) -> String {
  account.label
}

/// Record a brief or lasting cooldown for the exact snapshot used by a request.
/// Return the recorded limit, or an error if the credential changed or the
/// update failed. This does not select a replacement account.
pub fn mark_limited(
  account: Account,
  limit: rotation.Limit,
) -> Result(rotation.Limited, String) {
  let lasting = case limit {
    rotation.Brief -> False
    rotation.Lasting -> True
  }
  mark_selected(
    account.profile.home,
    account.profile.store,
    account.profile.name,
    account.native,
    lasting,
  )
}

/// Capture one environment variable as a key account. Return `None` for an
/// absent, empty, or undecodable value. This does not remember session affinity.
pub fn environment(profile: Profile, variable: String) -> Option(Account) {
  case environment_native(profile.store, variable) {
    None -> None
    Some(value) ->
      case snapshot(profile, value) {
        Ok(account) -> Some(account)
        Error(_) -> None
      }
  }
}

/// Make `lookups` the daemon-wide source of the environment variables that may
/// hold an API key for an endpoint. Each is called as `lookup(home, endpoint)`.
/// Environment discovery asks every lookup, including from native callers
/// without a runtime. Before any publication it finds only the variables that
/// a provider or saved profile names itself. Publish once per daemon, from
/// the installed `KeyEnvironmentPlugin` contributions.
@external(erlang, "albedo_key_accounts", "publish_environment")
pub fn publish_environment(
  lookups: List(fn(String, String) -> List(String)),
) -> Nil

@external(erlang, "albedo_key_accounts", "resolve_checked")
fn resolve_native(
  home: String,
  store: String,
  profile: String,
) -> Result(List(NativeAccount), String)

@external(erlang, "albedo_key_accounts", "fields")
fn fields(
  account: NativeAccount,
) -> Result(#(String, String, String, String), String)

@external(erlang, "albedo_key_accounts", "identity")
fn native_identity(account: NativeAccount) -> String

@external(erlang, "albedo_accounts", "order")
fn order(
  store: String,
  values: List(NativeAccount),
  session: String,
  identity: fn(NativeAccount) -> String,
) -> List(NativeAccount)

@external(erlang, "albedo_key_accounts", "remember")
fn remember_native(store: String, session: String, identity: String) -> Nil

@external(erlang, "albedo_key_accounts", "environment")
fn environment_native(store: String, variable: String) -> Option(NativeAccount)

@external(erlang, "albedo_key_accounts", "mark_selected")
fn mark_selected(
  home: String,
  store: String,
  profile: String,
  account: NativeAccount,
  lasting: Bool,
) -> Result(rotation.Limited, String)

@external(erlang, "albedo_key_accounts", "stored_checked")
fn stored_native(
  home: String,
  store: String,
) -> Result(List(NativeAccount), String)

@external(erlang, "albedo_key_accounts", "env")
fn environment_accounts_native(
  home: String,
  store: String,
  endpoint: String,
) -> List(NativeAccount)

@external(erlang, "albedo_key_accounts", "selected")
fn selected_native(account: NativeAccount) -> Bool

@external(erlang, "albedo_accounts", "limited")
fn limited_native(account: NativeAccount, now: Int) -> Bool
