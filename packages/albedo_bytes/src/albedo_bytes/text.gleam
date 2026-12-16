//// Native text conversion at foreign-data boundaries.

import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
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

/// Convert native character data to raw bytes, keeping Latin-1 code points as
/// single bytes when `latin1` is True and UTF-8 bytes otherwise.
pub fn to_raw_bytes(value: Dynamic, latin1: Bool) -> Result(BitArray, Nil) {
  let converted = case latin1 {
    True -> {
      let encoding = atom.create("latin1")
      albedo_protect.attempt(fn() {
        characters_to_binary_encoding(value, encoding, encoding)
      })
    }
    False -> albedo_protect.attempt(fn() { characters_to_binary(value) })
  }
  case converted {
    Ok(result) ->
      case decode.run(result, decode.bit_array) {
        Ok(bytes) -> Ok(bytes)
        Error(_) -> Error(Nil)
      }
    Error(_) -> Error(Nil)
  }
}

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(value: Dynamic) -> Dynamic

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary_encoding(
  value: Dynamic,
  in_encoding: Atom,
  out_encoding: Atom,
) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn as_text(bytes: BitArray) -> String
