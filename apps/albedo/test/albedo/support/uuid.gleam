//// Identifiers shaped as clients make them.

import albedo_bytes/digest
import albedo_clock
import gleam/crypto
import gleam/string

/// A fresh UUIDv7, as a client names a sign-in.
pub fn v7() -> String {
  let timestamp = albedo_clock.system_ms()
  let assert <<random_a:size(12), random_b:size(62), _:size(6)>> =
    crypto.strong_random_bytes(10)
  let hex =
    digest.hex(<<
      timestamp:size(48),
      7:size(4),
      random_a:size(12),
      2:size(2),
      random_b:size(62),
    >>)
  string.slice(hex, 0, 8)
  <> "-"
  <> string.slice(hex, 8, 4)
  <> "-"
  <> string.slice(hex, 12, 4)
  <> "-"
  <> string.slice(hex, 16, 4)
  <> "-"
  <> string.slice(hex, 20, 12)
}
