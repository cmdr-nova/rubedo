//// Byte operations for binary protocol decoders. Protocol framing stays with
//// the caller; these operations only validate, search, or compact binaries.

import albedo_bytes/term
import albedo_protect
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/result

/// Copy a small sub-binary only when retaining it would pin a much larger
/// allocation. Already compact values are returned without copying.
pub fn compact(bytes: BitArray) -> BitArray {
  let size = bit_array.byte_size(bytes)
  case referenced_byte_size(bytes) > int.max(4096, size * 4) {
    True -> binary_copy(bytes)
    False -> bytes
  }
}

/// The bytes before and after the first `separator` in `bytes`, found by the
/// runtime's binary search.
pub fn split_once(
  bytes: BitArray,
  separator: BitArray,
) -> Result(#(BitArray, BitArray), Nil) {
  case binary_split(bytes, separator) {
    [before, after] -> Ok(#(before, after))
    _ -> Error(Nil)
  }
}

@external(erlang, "binary", "split")
fn binary_split(bytes: BitArray, pattern: BitArray) -> List(BitArray)

/// Validate UTF-8 with the runtime, returning the same bytes as a String.
/// This is `bit_array.to_string`'s contract, checked in one runtime call
/// instead of one codepoint per Gleam call. `characters_to_binary` returns a
/// valid binary as the same term, so nothing is copied.
pub fn utf8(bytes: BitArray) -> Result(String, Nil) {
  use <- bool.guard(
    when: !is_binary(characters_to_binary(bytes)),
    return: Error(Nil),
  )
  Ok(unchecked_text(bytes))
}

const replacement_bytes = <<0xEF, 0xBF, 0xBD>>

/// Decode `bytes` as UTF-8, replacing each maximal ill-formed subpart and
/// any trailing partial byte with U+FFFD. Valid byte-aligned UTF-8 is returned
/// without copying.
pub fn utf8_lossy(bytes: BitArray) -> String {
  case bit_array.bit_size(bytes) % 8 {
    0 -> utf8_lossy_aligned(bytes, [])
    _ -> {
      let whole = bit_array.bit_size(bytes) / 8
      case bytes {
        <<aligned:bytes-size(whole), _:bits>> ->
          utf8_lossy_aligned(aligned, []) <> "\u{FFFD}"
        _ -> "\u{FFFD}"
      }
    }
  }
}

/// `utf8_lossy` of at most the first `limit` bytes of `bytes`. Decode output a
/// program or peer controls through this, not `utf8_lossy`: replacing every
/// invalid byte of an unbounded hostile input costs time and memory in
/// proportion to all of it. A cut inside a multibyte character becomes U+FFFD.
pub fn utf8_lossy_prefix(bytes: BitArray, limit: Int) -> String {
  // A partial trailing byte counts as one more byte against the limit.
  let whole = bit_array.bit_size(bytes) / 8
  let limit = int.max(limit, 0)
  case limit > whole {
    True -> utf8_lossy(bytes)
    False ->
      case bytes {
        <<prefix:bytes-size(limit), _:bits>> -> utf8_lossy(prefix)
        _ -> utf8_lossy(bytes)
      }
  }
}

fn utf8_lossy_aligned(bytes: BitArray, acc: List(BitArray)) -> String {
  let converted = characters_to_binary(bytes)
  case is_binary(converted), acc {
    True, [] -> unchecked_text(bytes)
    True, _ -> unchecked_text(bit_array.concat(list.reverse([bytes, ..acc])))
    False, _ -> {
      let valid = tuple_bytes_at(2, converted)
      let bad = tuple_bytes_at(3, converted)
      let rest = drop_ill_formed(bad)
      let next_acc = case valid {
        <<>> -> [replacement_bytes, ..acc]
        _ -> [replacement_bytes, valid, ..acc]
      }
      case rest {
        <<>> -> unchecked_text(bit_array.concat(list.reverse(next_acc)))
        _ -> utf8_lossy_aligned(rest, next_acc)
      }
    }
  }
}

/// Drop one maximal ill-formed subpart from `bytes`, which starts at an error
/// or incomplete sequence reported by `unicode:characters_to_binary`.
fn drop_ill_formed(bytes: BitArray) -> BitArray {
  case bytes {
    <<lead, rest:bytes>> -> drop_ill_formed_tail(lead, rest)
    _ -> <<>>
  }
}

fn drop_ill_formed_tail(lead: Int, rest: BitArray) -> BitArray {
  case lead {
    // 3-byte lead with valid 2nd byte, missing or invalid 3rd byte: consume 2.
    byte if byte >= 0xE0 && byte <= 0xEF ->
      drop_in_range(rest, three_byte_second_range(byte))
    // 4-byte lead: consume up to 3 bytes if the continuation prefix is valid.
    byte if byte >= 0xF0 && byte <= 0xF4 -> drop_four_byte_tail(byte, rest)
    // Any other ill-formed byte (lone continuation, C0..C1, F5..FF,
    // 2-byte lead without continuation, or 3/4-byte lead with invalid 2nd byte).
    _ -> rest
  }
}

fn drop_four_byte_tail(lead: Int, rest: BitArray) -> BitArray {
  let #(low, high) = four_byte_second_range(lead)
  case rest {
    <<second, after_second:bytes>> if second >= low && second <= high ->
      drop_in_range(after_second, #(0x80, 0xBF))
    _ -> rest
  }
}

fn drop_in_range(bytes: BitArray, range: #(Int, Int)) -> BitArray {
  let #(low, high) = range
  case bytes {
    <<byte, rest:bytes>> if byte >= low && byte <= high -> rest
    _ -> bytes
  }
}

fn three_byte_second_range(lead: Int) -> #(Int, Int) {
  case lead {
    0xE0 -> #(0xA0, 0xBF)
    0xED -> #(0x80, 0x9F)
    _ -> #(0x80, 0xBF)
  }
}

fn four_byte_second_range(lead: Int) -> #(Int, Int) {
  case lead {
    0xF0 -> #(0x90, 0xBF)
    0xF4 -> #(0x80, 0x8F)
    _ -> #(0x80, 0xBF)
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

type MatchFailure {
  Nomatch
}

type MatchOption {
  Scope(#(Int, Int))
}

fn no_match() -> Dynamic {
  term.to_dynamic(Nomatch)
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

@external(erlang, "erlang", "element")
fn tuple_bytes_at(index: Int, value: Dynamic) -> BitArray

@external(erlang, "erlang", "is_binary")
fn is_binary(value: Dynamic) -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn unchecked_text(bytes: BitArray) -> String

/// The bytes standard base64 `text` encodes, as OTP's `base64:decode/1` reads
/// it. It skips whitespace, requires valid `=` padding, and refuses URL-safe
/// `-` and `_`. Use `bit_array.base64_decode` when unpadded standard base64
/// without whitespace is expected.
pub fn base64_decode(text: String) -> Result(BitArray, Nil) {
  // `base64:decode/1` reports invalid input by raising.
  albedo_protect.attempt(fn() { erlang_base64_decode(text) })
  |> result.replace_error(Nil)
}

/// The bytes URL-safe base64 `text` encodes, as OTP's `base64` module reads
/// it without required padding. It skips whitespace and accepts padding, but
/// refuses `+` and `/`. Encode with `bit_array.base64_url_encode`.
pub fn base64_url_decode(text: String) -> Result(BitArray, Nil) {
  let options =
    dict.from_list([
      #(Mode, term.to_dynamic(Urlsafe)),
      #(Padding, dynamic.bool(False)),
    ])
  // `base64:decode/2` reports invalid input by raising.
  albedo_protect.attempt(fn() { erlang_base64_decode_options(text, options) })
  |> result.replace_error(Nil)
}

type Base64Option {
  Mode
  Padding
}

type Base64Mode {
  Urlsafe
}

@external(erlang, "base64", "decode")
fn erlang_base64_decode(text: String) -> BitArray

@external(erlang, "base64", "decode")
fn erlang_base64_decode_options(
  text: String,
  options: dict.Dict(Base64Option, Dynamic),
) -> BitArray
