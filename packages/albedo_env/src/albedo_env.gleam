//// Environment variables. `lookup` distinguishes an unset variable from an
//// empty one, and `get` reads both as `""`. `set` and `unset` change the
//// VM's environment, which every process and later child program shares.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/charlist.{type Charlist}
import gleam/list
import gleam/option.{type Option, None, Some}

/// The value of environment variable `name`, or `None` when it is unset.
/// A variable set to the empty string is `Some("")`.
pub fn lookup(name: String) -> Option(String) {
  let value = getenv(charlist.from_string(name))
  case decode.run(value, decode.bool) {
    Ok(False) -> None
    _ -> Some(characters_to_binary(value))
  }
}

/// The value of environment variable `name`, or `""` when it is unset.
pub fn get(name: String) -> String {
  option.unwrap(lookup(name), "")
}

/// Set environment variable `name` to `value`.
pub fn set(name: String, value: String) -> Nil {
  let _updated = putenv(charlist.from_string(name), charlist.from_string(value))
  Nil
}

/// Remove environment variable `name`. An unset variable stays unset.
pub fn unset(name: String) -> Nil {
  let _removed = unsetenv(charlist.from_string(name))
  Nil
}

/// Every environment variable currently set in the VM, as `#(name, value)`.
pub fn all() -> List(#(String, String)) {
  list.map(os_env(), fn(entry) {
    #(charlist.to_string(entry.0), charlist.to_string(entry.1))
  })
}

@external(erlang, "os", "env")
fn os_env() -> List(#(Charlist, Charlist))

@external(erlang, "os", "putenv")
fn putenv(name: Charlist, value: Charlist) -> Bool

@external(erlang, "os", "unsetenv")
fn unsetenv(name: Charlist) -> Bool

@external(erlang, "os", "getenv")
fn getenv(name: Charlist) -> Dynamic

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(characters: Dynamic) -> String
