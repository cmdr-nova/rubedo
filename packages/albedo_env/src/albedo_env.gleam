//// Environment variable lookups. `lookup` distinguishes an unset variable
//// from an empty one, and `get` reads both as `""`.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/charlist.{type Charlist}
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

@external(erlang, "os", "getenv")
fn getenv(name: Charlist) -> Dynamic

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(characters: Dynamic) -> String
