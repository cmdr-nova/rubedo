//// Byte operations for binary protocol decoders. Protocol framing stays with
//// the caller; these operations only validate, checksum, or compact binaries.

import albedo/harness/sdk/protect
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/result

/// CRC-32 of the complete bytes, used by framed protocols such as EventStream.
@external(erlang, "erlang", "crc32")
pub fn crc32(bytes: BitArray) -> Int

/// Copy a small sub-binary only when retaining it would pin a much larger
/// allocation. Already compact values are returned without copying.
@external(erlang, "albedo_sse_bytes", "compact")
pub fn compact(bytes: BitArray) -> BitArray

/// Validate UTF-8 with the runtime, returning the same bytes as a String.
@external(erlang, "albedo_sse_bytes", "utf8")
pub fn utf8(bytes: BitArray) -> Result(String, Nil)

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
