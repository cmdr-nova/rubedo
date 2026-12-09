//// Random and unique identifiers.
////
//// Random ids come from the operating system's strong random source. A
//// caller that needs a particular id shape builds it from these and from
//// `digest` in its own module.

import albedo_bytes/digest
import gleam/crypto

/// `bytes` random bytes as lowercase hex, `2 * bytes` characters long.
pub fn random_hex(bytes: Int) -> String {
  crypto.strong_random_bytes(bytes) |> digest.hex
}

/// `bytes` random bytes as unpadded URL-safe base64.
pub fn random_url(bytes: Int) -> String {
  crypto.strong_random_bytes(bytes) |> digest.base64_url
}

/// A positive integer no other call on this node returns.
pub fn unique_int() -> Int {
  unique_integer([Positive])
}

type UniqueOption {
  Positive
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(UniqueOption)) -> Int

/// A version-4-shaped UUID derived from the SHA-256 of `seed`. The same seed
/// always gives the same UUID, so a session keeps one id across requests
/// without storing it.
pub fn seeded_uuid(seed: String) -> String {
  case digest.sha256(<<seed:utf8>>) {
    <<
      time_low:bits-size(32),
      time_mid:bits-size(16),
      _:size(4),
      time_high:bits-size(12),
      _:size(2),
      variant_tail:bits-size(14),
      node:bits-size(48),
      _:bits,
    >> ->
      digest.hex(time_low)
      <> "-"
      <> digest.hex(time_mid)
      <> "-"
      <> digest.hex(<<4:4, time_high:bits>>)
      <> "-"
      <> digest.hex(<<2:2, variant_tail:bits>>)
      <> "-"
      <> digest.hex(node)
    _ -> {
      // nolint: avoid_panic -- digest.sha256 always returns 256 bits, covering the 128-bit UUID layout.
      panic as "digest.sha256 returned fewer than 128 bits"
    }
  }
}
