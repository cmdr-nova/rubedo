//// Hashes, encodings and a constant-time comparison for extensions.
////
//// Encoders produce lowercase hex, padded standard base64, and unpadded
//// URL-safe base64. Providers build ids and signatures in their own modules.

import gleam/bit_array
import gleam/crypto
import gleam/string

/// The SHA-256 digest of `data`.
pub fn sha256(data: BitArray) -> BitArray {
  crypto.hash(crypto.Sha256, data)
}

/// The SHA-1 digest of `data`.
pub fn sha1(data: BitArray) -> BitArray {
  crypto.hash(crypto.Sha1, data)
}

/// The HMAC-SHA-256 of `data` under `key`.
pub fn hmac_sha256(data: BitArray, key: BitArray) -> BitArray {
  crypto.hmac(data, crypto.Sha256, key)
}

/// `bytes` as lowercase hex, two characters per byte.
pub fn hex(bytes: BitArray) -> String {
  bytes |> bit_array.base16_encode |> string.lowercase
}

/// `bytes` as standard base64 with `=` padding.
pub fn base64(bytes: BitArray) -> String {
  bit_array.base64_encode(bytes, True)
}

/// `bytes` as URL-safe base64 without padding: `-` and `_` replace `+` and
/// `/`, so the text fits in URLs, file names and tool-call ids.
pub fn base64_url(bytes: BitArray) -> String {
  bit_array.base64_url_encode(bytes, False)
}

/// Whether two byte strings are equal, in time that depends only on their
/// length. Use it for secrets and signatures.
pub fn secure_equal(left: BitArray, right: BitArray) -> Bool {
  crypto.secure_compare(left, right)
}
