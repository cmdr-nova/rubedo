//// Browser OAuth sign-ins that the daemon runs for every client. An extension
//// describes its provider; `albedo_oauth` owns the callback listener, the
//// race with a pasted code, and sign-in commits. `albedo_auth_accounts` owns
//// account storage and public descriptors.

import albedo/harness/sdk/key_environment.{type KeyEnvironment}
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option}
import gleam/result
import gleam/string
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
    /// What clients show before this sign-in and before the first message on
    /// it, when the provider forbids its use outside its own apps.
    terms: Option(Terms),
  )
}

/// Puts a completed sign-in's credential into creds.json: given the current
/// document and the credential, the next document. It runs under the
/// settings lock, so it must be pure. A sign-in without one is stored as a
/// provider account under its login's `store` key.
pub type Keep =
  fn(Dynamic, Dynamic) -> Dynamic

/// A provider's terms warning. `about` names the account it concerns, and
/// clients record its dismissal under the notice id `terms:<provider>`.
pub type Terms {
  Terms(about: String, headline: String, paragraphs: List(String))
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

/// An RFC 8628 device authorization that the daemon runs: ask `server` for a
/// code at `code_path`, show it, and poll `token_path` until the person
/// approves. Every request is a POST carrying `headers`.
///
/// Build it inside the `device` callback, not when the extension is declared:
/// a sealed build caches declarations, so a server or header read from the
/// environment at declaration time would be frozen into the build.
pub type DeviceFlow {
  DeviceFlow(
    /// Base url of the authorization server; a trailing `/` is dropped.
    server: String,
    code_path: String,
    token_path: String,
    /// The extra fields of the code request and of each poll, and how the
    /// server expects them encoded. Each poll also carries `device_code`.
    payload: DevicePayload,
    headers: List(#(String, String)),
    /// What a sign-in waiting for approval reports.
    progress: String,
    /// The text shown with the code, given the user code and the
    /// verification url.
    instructions: fn(String, String) -> String,
    /// Builds the credential to store from the decoded token response, or
    /// says why the sign-in cannot complete. Called once, after approval.
    credential: fn(Dict(String, Dynamic)) ->
      Result(Dict(String, Dynamic), String),
  )
}

/// Request bodies of a device flow. JSON fields are written in name order.
pub type DevicePayload {
  Form(code: List(#(String, String)), token: List(#(String, String)))
  Json(code: List(#(String, json.Json)), token: List(#(String, json.Json)))
}

/// A `Device` callback that builds its flow each time a sign-in starts.
pub fn device(flow: fn() -> DeviceFlow) -> Callback {
  Device(fn() { device_start(flow()) })
}

/// Asks for a device code. On success returns the verification url, the
/// instructions, and the function that polls until approval, reporting
/// progress through its argument.
pub fn device_start(
  flow: DeviceFlow,
) -> Result(
  #(
    String,
    String,
    fn(fn(String) -> Nil) -> Result(Dict(String, Dynamic), String),
  ),
  String,
) {
  let #(code_body, token_body) = case flow.payload {
    Form(code:, token:) -> #(#(form_type, form_encode(code)), fn(device_code) {
      #(form_type, form_encode([#("device_code", device_code), ..token]))
    })
    Json(code:, token:) -> #(#(json_type, json_encode(code)), fn(device_code) {
      #(
        json_type,
        json_encode([#("device_code", json.string(device_code)), ..token]),
      )
    })
  }
  native_device_start(NativeDeviceFlow(
    server: flow.server,
    code_path: flow.code_path,
    token_path: flow.token_path,
    code_body:,
    token_body:,
    headers: flow.headers,
    progress: flow.progress,
    instructions: flow.instructions,
    credential: flow.credential,
  ))
}

const form_type = "application/x-www-form-urlencoded"

const json_type = "application/json"

/// The shape `albedo_device_flow:start/1` reads; its field order is part of
/// that contract.
type NativeDeviceFlow {
  NativeDeviceFlow(
    server: String,
    code_path: String,
    token_path: String,
    code_body: #(String, String),
    token_body: fn(String) -> #(String, String),
    headers: List(#(String, String)),
    progress: String,
    instructions: fn(String, String) -> String,
    credential: fn(Dict(String, Dynamic)) ->
      Result(Dict(String, Dynamic), String),
  )
}

@external(erlang, "albedo_device_flow", "start")
fn native_device_start(
  flow: NativeDeviceFlow,
) -> Result(
  #(
    String,
    String,
    fn(fn(String) -> Nil) -> Result(Dict(String, Dynamic), String),
  ),
  String,
)

/// A form body with every byte outside the unreserved set of RFC 3986
/// percent-encoded in upper case, including the sub-delimiters that
/// `uri.query_to_string` leaves as they are.
pub fn form_encode(fields: List(#(String, String))) -> String {
  fields
  |> list.map(fn(field) { quote(field.0) <> "=" <> quote(field.1) })
  |> string.join("&")
}

fn quote(text: String) -> String {
  quote_bytes(bit_array.from_string(text), "")
}

fn quote_bytes(bytes: BitArray, done: String) -> String {
  case bytes {
    <<byte, rest:bits>> -> quote_bytes(rest, done <> quote_byte(byte))
    _ -> done
  }
}

fn quote_byte(byte: Int) -> String {
  case
    { byte >= 0x41 && byte <= 0x5A }
    || { byte >= 0x61 && byte <= 0x7A }
    || { byte >= 0x30 && byte <= 0x39 }
    || byte == 0x2D
    || byte == 0x2E
    || byte == 0x5F
    || byte == 0x7E
  {
    True -> bit_array.to_string(<<byte>>) |> result.unwrap("")
    False -> "%" <> string.pad_start(int.to_base16(byte), 2, "0")
  }
}

/// A JSON object with its fields in name order; of repeated names the last
/// is kept.
pub fn json_encode(fields: List(#(String, json.Json))) -> String {
  fields
  |> list.fold(dict.new(), fn(found, field) {
    dict.insert(found, field.0, field.1)
  })
  |> dict.to_list
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  |> json.object
  |> json.to_string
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
/// `keep` stores the credential when the login's resolver supplies one.
@external(erlang, "albedo_oauth", "start_identified")
pub fn start_identified(
  home: String,
  id: String,
  provider: String,
  login: Option(Login),
  keep: Option(Keep),
  intent: String,
) -> Result(#(Bool, String), #(Int, String, String))

/// Read an identified sign-in as serialized JSON using the current login
/// declarations. Errors are `#(HTTP status, code, message)`.
@external(erlang, "albedo_oauth", "get_identified")
pub fn get_identified(
  home: String,
  id: String,
  logins: List(Login),
) -> Result(String, #(Int, String, String))

/// Submit a pasted code or callback URL to sign-in `id`. `match` is the
/// flow ETag precondition. Return the accepted flow's current JSON, or
/// `#(HTTP status, code, message)` for stale input or another failure.
@external(erlang, "albedo_oauth", "input_identified")
pub fn input_identified(
  home: String,
  id: String,
  match: String,
  text: String,
  logins: List(Login),
) -> Result(String, #(Int, String, String))

/// Cancel an identified sign-in and return its serialized representation.
/// Errors are `#(HTTP status, code, message)`.
@external(erlang, "albedo_oauth", "cancel_identified")
pub fn cancel_identified(
  home: String,
  id: String,
  logins: List(Login),
) -> Result(String, #(Int, String, String))

/// Change a saved account's label by public ID under the settings lock.
/// Environment accounts cannot be renamed. Return the public account as JSON
/// or `#(HTTP status, code, message)` on failure.
@external(erlang, "albedo_auth_accounts", "rename_account")
pub fn rename_account(
  home: String,
  logins: List(Login),
  id: String,
  label: String,
  keys: KeyEnvironment,
) -> Result(String, #(Int, String, String))

/// Create an identified key account for a supported key provider. `id` must
/// be a UUIDv7, and the key and endpoint must pass profile validation.
/// Return `#(created, public_account_json)` or `#(HTTP status, code, message)`.
/// An existing identity must match the original submitted intent.
@external(erlang, "albedo_auth_accounts", "put_key")
pub fn put_key(
  home: String,
  provider: String,
  id: String,
  endpoint: String,
  key: String,
  label: String,
) -> Result(#(Bool, String), #(Int, String, String))

/// Read the public authentication resource as serialized JSON under the
/// settings lock. Login declarations supply provider descriptors, and `keys`
/// names the environment key accounts. Errors are `#(HTTP status, code, message)`.
@external(erlang, "albedo_auth_accounts", "auth_snapshot")
pub fn auth_snapshot(
  home: String,
  logins: List(Login),
  keys: KeyEnvironment,
) -> Result(String, #(Int, String, String))

/// Every account `GET /auth` describes, with its Google project and
/// per-meter limit marks. Secret values are never part of it.
@external(erlang, "albedo_auth_accounts", "account_overview")
pub fn account_overview(
  home: String,
  logins: List(Login),
  keys: KeyEnvironment,
) -> Result(json.Json, String)

/// Remove a saved account by public ID under the settings lock.
/// Return `#(HTTP status, code, message)` when it cannot be removed.
@external(erlang, "albedo_auth_accounts", "remove_account")
pub fn remove_account(
  home: String,
  logins: List(Login),
  id: String,
  keys: KeyEnvironment,
) -> Result(Nil, #(Int, String, String))

/// Project saved credentials through this login's account descriptor callback.
/// An unreadable or missing store returns an empty list. The callback must
/// return public metadata and must not expose secrets.
@external(erlang, "albedo_auth_accounts", "accounts")
pub fn accounts(home: String, login: Login) -> List(Account)

/// The `iss` the authorization response carried (RFC 9207), for an
/// `exchange` that checks it.
@external(erlang, "albedo_oauth", "callback_issuer")
pub fn callback_issuer() -> Option(String)

/// Append a question mark and URL-encoded query fields to `base`.
/// Pass a base URL without an existing query string.
pub fn authorize_url(base: String, query: List(#(String, String))) -> String {
  base <> "?" <> uri.query_to_string(query)
}

/// Wait in a `Device` completion worker until the interval elapses or one
/// submitted input arrives. The input is consumed only as a wake signal.
/// Uses the shared test timer scale. Cancellation remains owned by OAuth,
/// which terminates the worker, including during this wait or HTTP calls.
@external(erlang, "albedo_oauth", "wait_for_input")
pub fn wait_for_input(milliseconds: Int) -> Nil
