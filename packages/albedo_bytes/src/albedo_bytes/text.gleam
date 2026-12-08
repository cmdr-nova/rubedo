//// Native text conversion at foreign-data boundaries.

import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}

/// Convert Unicode character data from a native caller. Incomplete or invalid
/// encoded text returns Ok(None); a value the converter cannot accept is Error.
/// This preserves the distinction made by OTP's Unicode conversion API.
pub fn from_characters(value: Dynamic) -> Result(Option(String), Nil) {
  case albedo_protect.attempt(fn() { characters_to_binary(value) }) {
    // A binary result is complete, valid UTF-8. The error and incomplete
    // results are tuples.
    Ok(converted) ->
      case decode.run(converted, decode.bit_array) {
        Ok(text) -> Ok(Some(as_text(text)))
        Error(_) -> Ok(None)
      }
    Error(_) -> Error(Nil)
  }
}

/// Convert Unicode character data from a native caller to UTF-8 text.
/// Incomplete or invalid encoded text and values the converter cannot accept
/// are an error.
pub fn to_string(value: Dynamic) -> Result(String, Nil) {
  case from_characters(value) {
    Ok(Some(text)) -> Ok(text)
    Ok(None) | Error(Nil) -> Error(Nil)
  }
}

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(value: Dynamic) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn as_text(bytes: BitArray) -> String
