//// Raw file access and atomic, synced 0600 writes under a supplied home.
//// Callers own decoding, file names, and error messages.

import gleam/option.{type Option}

/// Read the entire file as bytes. Any file error, including absence, is
/// `Error(Nil)`; the caller supplies a useful diagnostic and decodes the bytes.
@external(erlang, "albedo_sdk_file", "read")
pub fn read(path: String) -> Result(BitArray, Nil)

/// Read `name` joined to `home`, with the same error behavior as `read`.
/// The caller owns the path; this join is not a path-traversal check.
@external(erlang, "albedo_sdk_file", "home_read")
pub fn home_read(home: String, name: String) -> Result(BitArray, Nil)

/// Write text through a synced temporary file with mode 0600 and rename it
/// to `name` under `home`. Return `Error(Nil)` on failure. The caller owns
/// the path and concurrent update policy; this does not lock a read-modify-write.
@external(erlang, "albedo_sdk_file", "home_write")
pub fn home_write(home: String, name: String, text: String) -> Result(Nil, Nil)

/// Distinguishes a missing cache from a cache that could not be read.
@external(erlang, "albedo_sdk_file", "home_read_optional")
pub fn home_read_optional(
  home: String,
  name: String,
) -> Result(Option(BitArray), Nil)

/// Ensure the parent directories of a file path exist. Errors are retained for
/// the subsequent file operation, matching migration backup behavior.
@external(erlang, "albedo_sdk_file", "ensure_parent")
pub fn ensure_parent(path: String) -> Nil

/// Whether a path names a regular file.
@external(erlang, "albedo_sdk_file", "is_regular")
pub fn is_regular(path: String) -> Bool
