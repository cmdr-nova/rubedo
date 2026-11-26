//// The environment of the programs the daemon starts for a kernel or a model
//// tool, and how long a kernel outlives its daemon.

import albedo/network/trust
import albedo_env
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/charlist.{type Charlist}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string

/// Daemon variables a child keeps. Every other `ALBEDO_` variable is
/// removed.
const kept = [
  "ALBEDO_HOME",
  "ALBEDO_SSH",
  "ALBEDO_CELL_BACKGROUND_SECONDS",
  "ALBEDO_REMOTE_IDLE_SECONDS",
  "ALBEDO_KERNEL_MEMORY_BYTES",
]

/// Suffixes of the names that hold provider credentials or client tokens.
const secret_suffixes = ["_API_KEY", "_TOKEN"]

/// A kernel's grace without `ALBEDO_KERNEL_GRACE_SECONDS`: an hour.
const default_grace_seconds = 3600

/// The `open_port` `env` setting for a child: the trusted CA bundle, and an
/// unset (`false`) for every daemon token and provider key, keeping the
/// user's shell and tool environment. A port's environment adds to the
/// inherited one, so removals are named. Model tools must not inherit
/// provider credentials or the daemon's client token, and their OpenSSL
/// trusts the roots the daemon does.
pub fn clean() -> List(#(Charlist, Dynamic)) {
  let removed =
    os_env()
    |> list.filter_map(fn(entry) {
      case blocked(charlist.to_string(entry.0)) {
        True -> Ok(#(entry.0, dynamic.bool(False)))
        False -> Error(Nil)
      }
    })
  trust_environment()
  |> list.map(fn(entry) { #(entry.0, charlist_to_dynamic(entry.1)) })
  |> list.append(removed)
}

/// The whole environment a launched kernel gets, as `clean` leaves the
/// daemon's: what a spare adopts, since it was started before the session
/// it serves.
pub fn adopted() -> Dict(String, String) {
  let trusted =
    list.map(trust_environment(), fn(entry) {
      #(charlist.to_string(entry.0), charlist.to_string(entry.1))
    })
  let overridden = list.map(trusted, fn(entry) { entry.0 })
  os_env()
  |> list.map(fn(entry) {
    #(charlist.to_string(entry.0), charlist.to_string(entry.1))
  })
  |> list.filter(fn(entry) {
    !blocked(entry.0) && !list.contains(overridden, entry.0)
  })
  |> list.append(trusted)
  |> dict.from_list
}

/// Whether a child must not inherit the variable `name`.
pub fn blocked(name: String) -> Bool {
  case string.starts_with(name, "ALBEDO_") {
    True -> !list.contains(kept, name)
    False ->
      name == "PHOTON_PROJECT_SECRET"
      || list.any(secret_suffixes, string.ends_with(name, _))
  }
}

/// Seconds a kernel outlives its last attach: `ALBEDO_KERNEL_GRACE_SECONDS`
/// when it is a whole number of seconds, else an hour.
pub fn grace() -> Int {
  case albedo_env.lookup("ALBEDO_KERNEL_GRACE_SECONDS") {
    Some(text) ->
      case int.parse(text) {
        Ok(seconds) if seconds >= 0 -> seconds
        _ -> default_grace_seconds
      }
    None -> default_grace_seconds
  }
}

@external(erlang, "os", "env")
fn os_env() -> List(#(Charlist, Charlist))

/// `SSL_CERT_FILE` and `NIX_SSL_CERT_FILE` naming the filtered CA bundle.
fn trust_environment() -> List(#(Charlist, Charlist)) {
  trust.environment()
}

@external(erlang, "gleam_stdlib", "identity")
fn charlist_to_dynamic(value: Charlist) -> Dynamic
