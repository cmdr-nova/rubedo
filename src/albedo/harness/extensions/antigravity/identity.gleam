//// The identity Antigravity requests present: the OAuth client, the client
//// version in the user agent, and the session number.

import albedo_env
import albedo_env/file_status
import albedo_file
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/result

const encoded_client_id =
  "MTA3MTAwNjA2MDU5MS10bWhzc2luMmgyMWxjcmUyMzV2dG9sb2poNGc0MDNlcC5hcHBzLmdvb2dsZXVzZXJjb250ZW50LmNvbQ=="

const encoded_client_secret = "R09DU1BYLUs1OEZXUjQ4NkxkTEoxbUxCOHNYQzR6NnFEQWY="

/// The client version the user agent claims until discovery records one.
pub const default_version = "2.32.1"

/// Where discovery caches the offered models and the client version.
pub const catalog_name = "antigravity.json"

pub fn client_id() -> String {
  decoded(encoded_client_id)
}

pub fn client_secret() -> String {
  decoded(encoded_client_secret)
}

fn decoded(text: String) -> String {
  let assert Ok(bytes) = bit_array.base64_decode(text)
  let assert Ok(text) = bit_array.to_string(bytes)
  text
}

/// The backend gates newer models on this client version. The os and arch
/// are pinned to the reference darwin/arm64 build regardless of the host.
pub fn user_agent(home: String) -> String {
  user_agent_for(effective_version(cached_version(home)))
}

/// The user agent for sign-in, before any discovery.
pub fn sign_in_user_agent() -> String {
  user_agent_for(effective_version(default_version))
}

pub fn user_agent_for(version: String) -> String {
  let build = case version {
    "2.32.1" -> "; cl=1021296516"
    _ -> ""
  }
  "antigravity/hub/"
  <> version
  <> " (aidev_client; os_type=darwin; arch=arm64"
  <> build
  <> ")"
}

fn effective_version(fallback: String) -> String {
  case albedo_env.get("ALBEDO_ANTIGRAVITY_VERSION") {
    "" -> fallback
    pinned -> pinned
  }
}

fn cached_version(home: String) -> String {
  let version = {
    use bytes <- result.try(
      albedo_file.read(file_status.join(home, catalog_name)),
    )
    json.parse_bits(bytes, decode.at(["version"], decode.string))
    |> result.replace_error(Nil)
  }
  case version {
    Ok("") | Error(Nil) -> default_version
    Ok(version) -> version
  }
}

/// Albedo's session id hashed with FNV-1a 64, as a signed decimal, because
/// the native client's seed is not known.
pub fn session_number(seed: String) -> String {
  let hash = fnv1a(<<seed:utf8>>, 0xcbf29ce484222325)
  case hash >= 0x8000000000000000 {
    True -> hash - 0x10000000000000000
    False -> hash
  }
  |> int.to_string
}

fn fnv1a(data: BitArray, hash: Int) -> Int {
  case data {
    <<byte, rest:bytes>> ->
      fnv1a(
        rest,
        int.bitwise_and(
          int.bitwise_exclusive_or(hash, byte) * 0x100000001b3,
          0xffffffffffffffff,
        ),
      )
    _ -> hash
  }
}
