//// Native text conversion and pattern captures at foreign-data boundaries.

import gleam/dynamic.{type Dynamic}
import gleam/option.{type Option}

/// Convert Unicode character data from a native caller. Incomplete or invalid
/// encoded text returns Ok(None); a value the converter cannot accept is Error.
/// This preserves the distinction made by OTP's Unicode conversion API.
@external(erlang, "albedo_sdk_text", "from_characters")
pub fn from_characters(value: Dynamic) -> Result(Option(String), Nil)

/// All matches' captured groups as UTF-8 strings, excluding the whole match.
/// No matches returns an empty list; an invalid pattern or non-UTF-8 capture
/// returns Error.
@external(erlang, "albedo_sdk_text", "captures")
pub fn captures(
  text: String,
  pattern: String,
) -> Result(List(List(String)), Nil)
