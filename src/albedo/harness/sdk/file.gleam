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

/// Failures from bounded byte reads. EOF is a successful empty byte array.
pub type ReadError {
  InvalidRange
  Unavailable
}

/// Read at most `limit` bytes from the start, closing the descriptor on every
/// outcome. Negative bounds are rejected. This does not resolve symlinks or
/// validate file identity; the feature owns those checks.
pub fn read_prefix(path: String, limit: Int) -> Result(BitArray, ReadError) {
  read_range(path, 0, limit)
}

/// Read at most `limit` bytes at a nonnegative byte offset. A zero limit or
/// offset at or beyond EOF returns empty bytes. The descriptor is always closed.
@external(erlang, "albedo_sdk_file", "read_range")
pub fn read_range(
  path: String,
  offset: Int,
  limit: Int,
) -> Result(BitArray, ReadError)

/// Serialize a callback for one home and file name within this daemon. Waits
/// until granted; caller death releases the lock. Nested calls for the same key
/// are unsupported. This is independent of the settings/credentials lock and
/// does not coordinate other OS processes. The callback owns read/merge/write
/// policy. Do not acquire another lock from it in an inconsistent order.
@external(erlang, "albedo_sdk_file", "with_lock")
pub fn with_lock(home: String, name: String, run: fn() -> a) -> Result(a, Nil)

/// Like `with_lock`, but wait at most `wait_ms` milliseconds for admission.
/// Return `Error(Nil)` without running the callback when busy. The acquisition
/// timeout does not limit a callback that has already acquired the lock.
@external(erlang, "albedo_sdk_file", "with_lock_timeout")
pub fn with_lock_timeout(
  home: String,
  name: String,
  wait_ms: Int,
  run: fn() -> a,
) -> Result(a, Nil)
