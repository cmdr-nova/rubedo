//// Native text conversion and pattern captures at foreign-data boundaries.

import albedo/harness/sdk/protect
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}

/// Convert Unicode character data from a native caller. Incomplete or invalid
/// encoded text returns Ok(None); a value the converter cannot accept is Error.
/// This preserves the distinction made by OTP's Unicode conversion API.
pub fn from_characters(value: Dynamic) -> Result(Option(String), Nil) {
  case protect.attempt(fn() { characters_to_binary(value) }) {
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

/// All matches' captured groups as UTF-8 strings, excluding the whole match.
/// No matches returns an empty list; an invalid pattern or non-UTF-8 capture
/// returns Error.
pub fn captures(
  text: String,
  pattern: String,
) -> Result(List(List(String)), Nil) {
  case compile(pattern) {
    Error(_) -> Error(Nil)
    Ok(compiled) ->
      case run(text, compiled, [Global, Capture(AllButFirst, Binary)]) {
        Nomatch -> Ok([])
        // The pattern is compiled without `unicode`, so a group can end
        // inside a multibyte character.
        Match(groups) ->
          list.try_map(groups, list.try_map(_, bit_array.to_string))
      }
  }
}

type Compiled

/// `re:run` options, which these constructors spell as Erlang terms.
type RunOption {
  Global
  Capture(CaptureGroups, CaptureType)
}

type CaptureGroups {
  AllButFirst
}

type CaptureType {
  Binary
}

type Matched {
  Nomatch
  Match(List(List(BitArray)))
}

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(value: Dynamic) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn as_text(bytes: BitArray) -> String

@external(erlang, "re", "compile")
fn compile(pattern: String) -> Result(Compiled, Dynamic)

@external(erlang, "re", "run")
fn run(text: String, pattern: Compiled, options: List(RunOption)) -> Matched
