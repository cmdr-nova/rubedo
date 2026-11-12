//// Mistral's browser sign-in, as Mistral Vibe runs it: start a process on the
//// console with a PKCE challenge, wait while the person signs in, then trade
//// the exchange token and verifier for an API key. The key never expires, so
//// it is saved as a key account like a pasted one.
////
//// This module builds the requests, the PKCE pair, the check on the URLs the
//// console returns, and the stored credential. `albedo_mistral` sends the
//// requests and runs the status poll.

import albedo/clock
import albedo/harness/sdk/digest
import albedo/harness/sdk/oauth
import albedo/harness/sdk/rotation
import albedo/openai_api/catalog as model_catalog
import gleam/bit_array
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/json
import gleam/option.{Some}
import gleam/string
import gleam/uri

const console_url = "https://console.mistral.ai"

/// What `albedo_mistral:start/2` reads; its field order is part of that
/// contract.
type Native {
  Native(
    /// The console's base url, without a trailing `/`.
    console: String,
    /// The console's API root: `console` followed by `/api`.
    api: String,
    /// The JSON body that starts the sign-in.
    start_body: String,
    /// Whether the returned sign-in url and poll url are the console's own.
    valid: fn(String, String) -> Bool,
    /// The JSON body that trades an exchange token for a key.
    exchange_body: fn(String) -> String,
    /// The credential to store for a minted API key.
    credential: fn(String) -> Dict(String, Dynamic),
  )
}

/// Starts a sign-in against Mistral's console.
pub fn device_start() -> Result(
  #(
    String,
    String,
    fn(fn(String) -> Nil) -> Result(Dict(String, Dynamic), String),
  ),
  String,
) {
  device_start_at(console_url)
}

/// Starts a sign-in against the console at `console`, so a test can serve it.
pub fn device_start_at(
  console: String,
) -> Result(
  #(
    String,
    String,
    fn(fn(String) -> Nil) -> Result(Dict(String, Dynamic), String),
  ),
  String,
) {
  let console = model_catalog.root(console)
  let api = console <> "/api"
  let verifier = verifier(crypto.strong_random_bytes(64))
  native_start(
    Native(
      console:,
      api:,
      start_body: oauth.json_encode([
        #("code_challenge", json.string(challenge(verifier))),
        #("code_challenge_method", json.string("S256")),
      ]),
      valid: fn(sign_in, poll) { under(sign_in, console) && under(poll, api) },
      exchange_body: fn(token) {
        oauth.json_encode([
          #("exchange_token", json.string(token)),
          #("code_verifier", json.string(verifier)),
        ])
      },
      credential:,
    ),
    clock.system_ms,
  )
}

/// The PKCE verifier for `bytes`: unpadded URL-safe base64.
pub fn verifier(bytes: BitArray) -> String {
  digest.base64_url(bytes)
}

/// The S256 PKCE challenge for `verifier`.
pub fn challenge(verifier: String) -> String {
  digest.sha256(bit_array.from_string(verifier))
  |> digest.base64_url
}

/// Whether `url` is on `base`'s origin (scheme, host and port all equal as
/// written; `uri.parse` lowercases a scheme, so it is also checked in the
/// text) and its path is `base`'s path or below it. The path is compared
/// as written, without resolving dot segments.
pub fn under(url: String, base: String) -> Bool {
  case uri.parse(url), uri.parse(base) {
    Ok(target), Ok(root) ->
      case target.scheme, target.host, root.scheme, root.host {
        Some(scheme), Some(host), Some(root_scheme), Some(root_host) ->
          scheme == root_scheme
          && string.starts_with(url, scheme <> ":")
          && string.starts_with(base, root_scheme <> ":")
          && host == root_host
          && target.port == root.port
          && {
            target.path == root.path
            || string.starts_with(target.path, root.path <> "/")
          }
        _, _, _, _ -> False
      }
    _, _ -> False
  }
}

/// A minted key has no endpoint of its own: the profile's base url applies.
pub fn credential(key: String) -> Dict(String, Dynamic) {
  dict.from_list([
    #("type", dynamic.string("key")),
    #("apiKey", dynamic.string(key)),
    #("endpoint", dynamic.string("")),
    #("label", dynamic.string("Mistral sign-in " <> rotation.key_label(key))),
  ])
}

@external(erlang, "albedo_mistral", "start")
fn native_start(
  sign_in: Native,
  now: fn() -> Int,
) -> Result(
  #(
    String,
    String,
    fn(fn(String) -> Nil) -> Result(Dict(String, Dynamic), String),
  ),
  String,
)
