//// Byte operations for binary protocol decoders. Protocol framing stays with
//// the caller; these operations only validate, checksum, or compact binaries.

import albedo/harness/sdk/protect
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/int
import gleam/result

/// CRC-32 of the complete bytes, used by framed protocols such as EventStream.
@external(erlang, "erlang", "crc32")
pub fn crc32(bytes: BitArray) -> Int

/// Copy a small sub-binary only when retaining it would pin a much larger
/// allocation. Already compact values are returned without copying.
pub fn compact(bytes: BitArray) -> BitArray {
  let size = bit_array.byte_size(bytes)
  case referenced_byte_size(bytes) > int.max(4096, size * 4) {
    True -> binary_copy(bytes)
    False -> bytes
  }
}

/// Validate UTF-8 with the runtime, returning the same bytes as a String.
/// This is `bit_array.to_string`'s contract, checked in one runtime call
/// instead of one codepoint per Gleam call. `characters_to_binary` returns a
/// valid binary as the same term, so nothing is copied.
pub fn utf8(bytes: BitArray) -> Result(String, Nil) {
  case is_binary(characters_to_binary(bytes)) {
    True -> Ok(unchecked_text(bytes))
    False -> Error(Nil)
  }
}

/// The offset of the first LF or CR in `bytes`, or -1. Two single-byte
/// searches: a one-byte pattern is a memchr, while a two-alternative pattern
/// is compiled on every call and matched by automaton. The CR search is
/// scoped to the bytes before the LF.
pub fn newline(bytes: BitArray) -> Int {
  let lf = binary_match(bytes, <<10>>, [])
  case lf == no_match() {
    True -> carriage_return(bytes, bit_array.byte_size(bytes), -1)
    False -> {
      let at = match_start(lf)
      carriage_return(bytes, at, at)
    }
  }
}

fn carriage_return(bytes: BitArray, before: Int, default: Int) -> Int {
  case before {
    0 -> default
    _ -> {
      let cr = binary_match(bytes, <<13>>, [Scope(#(0, before))])
      case cr == no_match() {
        True -> default
        False -> match_start(cr)
      }
    }
  }
}

type MatchOption {
  Scope(#(Int, Int))
}

fn no_match() -> Dynamic {
  atom.to_dynamic(atom.create("nomatch"))
}

@external(erlang, "binary", "match")
fn binary_match(
  subject: BitArray,
  pattern: BitArray,
  options: List(MatchOption),
) -> Dynamic

/// The start of a `{Start, Length}` match.
@external(erlang, "erlang", "element")
fn match_start_at(index: Int, found: Dynamic) -> Int

fn match_start(found: Dynamic) -> Int {
  match_start_at(1, found)
}

@external(erlang, "binary", "referenced_byte_size")
fn referenced_byte_size(bytes: BitArray) -> Int

@external(erlang, "binary", "copy")
fn binary_copy(bytes: BitArray) -> BitArray

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(bytes: BitArray) -> Dynamic

@external(erlang, "erlang", "is_binary")
fn is_binary(value: Dynamic) -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn unchecked_text(bytes: BitArray) -> String

/// The bytes URL-safe base64 `text` encodes, as OTP's `base64` module reads
/// it without required padding. It skips whitespace and accepts padding, but
/// refuses `+` and `/`. Encode with `bit_array.base64_url_encode`.
pub fn base64_url_decode(text: String) -> Result(BitArray, Nil) {
  let options =
    dict.from_list([
      #(atom.create("mode"), atom.to_dynamic(atom.create("urlsafe"))),
      #(atom.create("padding"), dynamic.bool(False)),
    ])
  // `base64:decode/2` reports invalid input by raising.
  protect.attempt(fn() { base64_decode(text, options) })
  |> result.replace_error(Nil)
}

@external(erlang, "base64", "decode")
fn base64_decode(text: String, options: dict.Dict(Atom, Dynamic)) -> BitArray
