//// Raw file access and atomic, synced 0600 writes under a supplied home.
//// Callers own decoding, file names, and error messages.

import albedo/harness/sdk/credential_store
import albedo/harness/sdk/protect
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/option.{type Option, None, Some}
import gleam/result

/// Read the entire file as bytes. Any file error, including absence, is
/// `Error(Nil)`; the caller supplies a useful diagnostic and decodes the bytes.
pub fn read(path: String) -> Result(BitArray, Nil) {
  read_file(path) |> result.replace_error(Nil)
}

/// Read `name` joined to `home`, with the same error behavior as `read`.
/// The caller owns the path; this join is not a path-traversal check.
pub fn home_read(home: String, name: String) -> Result(BitArray, Nil) {
  read(join(home, name))
}

/// Write text through a synced temporary file with mode 0600 and rename it
/// to `name` under `home`. Return `Error(Nil)` on failure. The caller owns
/// the path and concurrent update policy; this does not lock a read-modify-write.
pub fn home_write(
  home: String,
  name: String,
  text: String,
) -> Result(Nil, Nil) {
  credential_store.write(join(home, name), dynamic.string(text))
  |> result.replace_error(Nil)
}

/// Removes the file at `path`. A file that is already gone, or cannot be
/// removed, is left for the caller's next write to replace.
pub fn delete(path: String) -> Nil {
  let _ = delete_file(path)
  Nil
}

/// Distinguishes a missing cache from a cache that could not be read.
pub fn home_read_optional(
  home: String,
  name: String,
) -> Result(Option(BitArray), Nil) {
  case read_file(join(home, name)) {
    Ok(bytes) -> Ok(Some(bytes))
    Error(reason) ->
      case reason == atom.to_dynamic(atom.create("enoent")) {
        True -> Ok(None)
        False -> Error(Nil)
      }
  }
}

/// Ensure the parent directories of a file path exist. Errors are retained for
/// the subsequent file operation, matching migration backup behavior.
pub fn ensure_parent(path: String) -> Nil {
  let _ = ensure_dir(path)
  Nil
}

/// Whether a path names a regular file.
@external(erlang, "filelib", "is_regular")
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
pub fn read_range(
  path: String,
  offset: Int,
  limit: Int,
) -> Result(BitArray, ReadError) {
  case offset < 0 || limit < 0 {
    True -> Error(InvalidRange)
    False ->
      case open_file(path, [Read, Binary, Raw]) {
        Error(_) -> Error(Unavailable)
        Ok(file) -> {
          // `file:pread` raises `badarg` for a range the OS cannot address.
          let read = protect.attempt(fn() { pread(file, offset, limit) })
          let _ = close_file(file)
          case read {
            Error(_) -> Error(InvalidRange)
            Ok(answer) ->
              case answer == atom.to_dynamic(atom.create("eof")) {
                True -> Ok(<<>>)
                False ->
                  decode.run(answer, ok_bytes())
                  |> result.replace_error(Unavailable)
              }
          }
        }
      }
  }
}

/// Serialize a callback for one home and file name within this daemon. Waits
/// until granted; caller death releases the lock. Nested calls for the same key
/// are unsupported. This is independent of the settings/credentials lock and
/// does not coordinate other OS processes. The callback owns read/merge/write
/// policy. Do not acquire another lock from it in an inconsistent order.
pub fn with_lock(home: String, name: String, run: fn() -> a) -> Result(a, Nil) {
  with_path_lock(join(home, name), run)
}

/// `with_lock` for a file named by its whole path.
pub fn with_path_lock(path: String, run: fn() -> a) -> Result(a, Nil) {
  granted(trans_forever(AlbedoSdkFile(absname(path)), run, Infinity))
}

/// Like `with_lock`, but wait at most `wait_ms` milliseconds for admission.
/// Return `Error(Nil)` without running the callback when busy. The acquisition
/// timeout does not limit a callback that has already acquired the lock.
pub fn with_lock_timeout(
  home: String,
  name: String,
  wait_ms: Int,
  run: fn() -> a,
) -> Result(a, Nil) {
  granted(trans(lock_key(home, name), run, wait_ms))
}

/// `{ok, Bytes}` from `file:pread`.
fn ok_bytes() -> decode.Decoder(BitArray) {
  use tag <- decode.field(0, atom.decoder())
  use bytes <- decode.field(1, decode.bit_array)
  case tag == atom.create("ok") {
    True -> decode.success(bytes)
    False -> decode.failure(bytes, "ok")
  }
}

/// The lock key, `{albedo_sdk_file, AbsolutePath}`.
type LockKey {
  AlbedoSdkFile(path: String)
}

fn lock_key(home: String, name: String) -> LockKey {
  AlbedoSdkFile(absname(join(home, name)))
}

/// `harness/lock.trans` answers `{ok, Value}` or `busy`.
fn granted(answer: Dynamic) -> Result(a, Nil) {
  case answer == atom.to_dynamic(atom.create("busy")) {
    True -> Error(Nil)
    False -> Ok(element(2, answer))
  }
}

type File

/// `file:open` modes, which these constructors spell as Erlang atoms.
type Mode {
  Read
  Binary
  Raw
}

type Forever {
  Infinity
}

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "filename", "join")
fn join(home: String, name: String) -> String

@external(erlang, "filename", "absname")
fn absname(path: String) -> String

@external(erlang, "filelib", "ensure_dir")
fn ensure_dir(path: String) -> Dynamic

@external(erlang, "file", "delete")
fn delete_file(path: String) -> Dynamic

@external(erlang, "file", "open")
fn open_file(path: String, modes: List(Mode)) -> Result(File, Dynamic)

@external(erlang, "file", "close")
fn close_file(file: File) -> Dynamic

@external(erlang, "file", "pread")
fn pread(file: File, at: Int, size: Int) -> Dynamic

@external(erlang, "albedo@harness@lock", "trans")
fn trans(key: LockKey, run: fn() -> a, timeout: Int) -> Dynamic

@external(erlang, "albedo@harness@lock", "trans")
fn trans_forever(key: LockKey, run: fn() -> a, timeout: Forever) -> Dynamic

@external(erlang, "erlang", "element")
fn element(index: Int, tuple: Dynamic) -> a
