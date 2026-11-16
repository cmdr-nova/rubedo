//// Entity tags (RFC 9110 section 8.8.3).

import albedo_bytes/digest
import gleam/bit_array

/// The strong validator for an encoded representation: its quoted
/// lowercase SHA-256, which changes with any byte of `representation`.
pub fn strong(representation: String) -> String {
  "\""
  <> digest.hex(digest.sha256(bit_array.from_string(representation)))
  <> "\""
}
