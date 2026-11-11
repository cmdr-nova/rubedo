//// Browser OAuth sign-ins that the daemon runs for every client. An extension
//// describes its provider; `albedo_oauth` owns the callback listener, the
//// race with a pasted code, and sign-in commits. `albedo_auth_accounts` owns
//// account storage and public descriptors.

import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option}
import gleam/uri

pub type LoginKind {
  Model
  Service
}

pub type Login {
  Login(
    /// The profile extension this sign-in serves, e.g. "codex".
    provider: String,
    label: String,
    detail: String,
    kind: LoginKind,
    /// The creds.json accounts key holding one account object or an array of them.
    store: String,
    callback: Callback,
    /// The authorize url for a grant, or why this sign-in cannot start.
    authorize: fn(Grant) -> Result(String, String),
    /// Trades the code for the credential object to store. `progress`
    /// reports slow follow-up steps such as account provisioning.
    exchange: fn(Grant, String, fn(String) -> Nil) ->
      Result(Dict(String, Dynamic), String),
    /// Names a stored credential. Equal ids are the same account.
    account: fn(Dynamic) -> Account,
  )
}

/// The loopback redirect, or a provider-polled device authorization flow.
/// A fixed port fails when busy because the provider allowlists that exact
/// redirect; otherwise an ephemeral port is used.
pub type Callback {
  Callback(host: String, port: Int, path: String, fixed: Bool)
  Device(
    start: fn() ->
      Result(
        #(
          String,
          String,
          fn(fn(String) -> Nil) -> Result(Dict(String, Dynamic), String),
        ),
        String,
      ),
  )
}

/// One sign-in attempt: the redirect it uses, its state nonce, and the PKCE pair.
pub type Grant {
  Grant(redirect: String, state: String, verifier: String, challenge: String)
}

pub type Account {
  Account(id: String, label: String, detail: String, selected: Bool)
}

/// Whether the user selected a stored credential: `"selected": true`.
pub fn selected(credential: Dynamic) -> Bool {
  decode.run(credential, decode.at(["selected"], decode.bool)) == Ok(True)
}

/// "limited until <time>" while a stored credential is inside a recorded
/// limit, read from its `limitedUntil`; empty otherwise. A credential limited
/// only per meter has no single time to show, so it shows nothing.
pub fn limit_detail(credential: Dynamic, now_ms: Int) -> String {
  case
    limited(credential, now_ms),
    decode.run(credential, decode.at(["limitedUntil"], decode.int))
  {
    True, Ok(until) -> "limited until " <> local_time(until)
    _, _ -> ""
  }
}

/// Whether a stored credential map is inside a recorded rate limit at
/// `now_ms`, by its legacy `limitedUntil` or any per-meter mark.
@external(erlang, "albedo_accounts", "limited")
fn limited(credential: Dynamic, now_ms: Int) -> Bool

/// A limit's end as /login shows it: `HH:MM` today, else with the date.
@external(erlang, "albedo_accounts", "local_time")
pub fn local_time(ms: Int) -> String

/// Durable identified login operations. The owner stores only a keyed digest
/// of the submitted intent and safe flow metadata, never submitted values.
@external(erlang, "albedo_oauth", "start_identified")
pub fn start_identified(
  home: String,
  id: String,
  provider: String,
  login: Option(Login),
  intent: String,
) -> Result(#(Bool, String), #(Int, String, String))

@external(erlang, "albedo_oauth", "get_identified")
pub fn get_identified(
  home: String,
  id: String,
  logins: List(Login),
) -> Result(String, #(Int, String, String))

@external(erlang, "albedo_oauth", "input_identified")
pub fn input_identified(
  home: String,
  id: String,
  match: String,
  text: String,
  logins: List(Login),
) -> Result(String, #(Int, String, String))

@external(erlang, "albedo_oauth", "cancel_identified")
pub fn cancel_identified(
  home: String,
  id: String,
  logins: List(Login),
) -> Result(String, #(Int, String, String))

@external(erlang, "albedo_auth_accounts", "rename_account")
pub fn rename_account(
  home: String,
  logins: List(Login),
  id: String,
  label: String,
) -> Result(String, #(Int, String, String))

@external(erlang, "albedo_auth_accounts", "put_key")
pub fn put_key(
  home: String,
  provider: String,
  id: String,
  endpoint: String,
  key: String,
  label: String,
) -> Result(#(Bool, String), #(Int, String, String))

@external(erlang, "albedo_auth_accounts", "auth_snapshot")
pub fn auth_snapshot(
  home: String,
  logins: List(Login),
) -> Result(String, #(Int, String, String))

/// Every account `GET /auth` describes, with its Google project and
/// per-meter limit marks. Secret values are never part of it.
@external(erlang, "albedo_auth_accounts", "account_overview")
pub fn account_overview(
  home: String,
  logins: List(Login),
) -> Result(json.Json, String)

@external(erlang, "albedo_auth_accounts", "remove_account")
pub fn remove_account(
  home: String,
  logins: List(Login),
  id: String,
) -> Result(Nil, #(Int, String, String))

@external(erlang, "albedo_auth_accounts", "accounts")
pub fn accounts(home: String, login: Login) -> List(Account)

/// The `iss` the authorization response carried (RFC 9207), for an
/// `exchange` that checks it.
@external(erlang, "albedo_oauth", "callback_issuer")
pub fn callback_issuer() -> Option(String)

pub fn authorize_url(base: String, query: List(#(String, String))) -> String {
  base <> "?" <> uri.query_to_string(query)
}
