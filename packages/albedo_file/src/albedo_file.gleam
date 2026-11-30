//// Files by path: whole and bounded reads, atomic replacement through a
//// temporary file with its mode set before any byte is written, and a lock
//// per path that serializes callers within the VM. Callers own decoding,
//// file names, and error messages. `albedo_file/info` describes a path and
//// lists a directory, and `albedo_file/revision` reads and sets a file's
//// size and modification time.

import albedo_process/lock
import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result

/// Read the entire file as bytes. Any file error, including absence, is
/// `Error(Nil)`; the caller supplies a useful diagnostic and decodes the bytes.
pub fn read(path: String) -> Result(BitArray, Nil) {
  read_file(path) |> result.replace_error(Nil)
}

/// Read the entire file, telling a missing file, `Ok(None)`, from one that
/// could not be read.
pub fn read_optional(path: String) -> Result(Option(BitArray), Nil) {
  case read_file(path) {
    Ok(bytes) -> Ok(Some(bytes))
    Error(reason) ->
      case reason == atom.to_dynamic(atom.create("enoent")) {
        True -> Ok(None)
        False -> Error(Nil)
      }
  }
}

/// Failures from bounded byte reads. EOF is a successful empty byte array.
pub type ReadError {
  InvalidRange
  Unavailable
}

/// Read at most `limit` bytes from the start, closing the descriptor on every
/// outcome. Negative bounds are rejected. This does not resolve symlinks or
/// validate file identity; the caller owns those checks.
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
          let read = albedo_protect.attempt(fn() { pread(file, offset, limit) })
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

/// Why a replacement failed: the error OTP's file module reported, such as
/// `enospc`, `eacces`, or `eisdir`.
pub type WriteError {
  WriteError(reason: Atom)
}

/// Replace `path` with `bytes`, synced and readable and writable by its
/// owner only, mode 0600. See `replace`.
pub fn write_private(path: String, bytes: BitArray) -> Result(Nil, WriteError) {
  replace(path, bytes, sync: True, mode: Some(0o600))
}

/// Why a durable replacement failed.
pub type DurableError {
  /// The file still holds its old bytes.
  NotReplaced(WriteError)
  /// The new bytes replaced the file, but syncing its directory failed. A
  /// reader sees the new bytes, yet a crash could still bring back the old
  /// ones. `sync_parent` finishes the job once it succeeds.
  NotDurable(WriteError)
}

/// Replace `path` as `write_private` does, then sync its directory, so the
/// replacement survives a crash or power loss once this returns `Ok`.
pub fn write_private_durable(
  path: String,
  bytes: BitArray,
) -> Result(Nil, DurableError) {
  use _ <- result.try(
    write_private(path, bytes) |> result.map_error(NotReplaced),
  )
  sync_parent(path) |> result.map_error(NotDurable)
}

/// Sync the directory that holds `path`, so a rename into it survives a
/// crash.
pub fn sync_parent(path: String) -> Result(Nil, WriteError) {
  sync_directory(dirname(path)) |> result.map_error(fn(failed) { failed.error })
}

/// Which step of a directory sync failed.
pub type DirectoryError {
  /// The directory could not be opened.
  OpenFailed(error: WriteError)
  /// The directory was opened, but syncing it failed.
  SyncFailed(error: WriteError)
}

/// Sync `directory`, so a rename or a new entry in it survives a crash.
pub fn sync_directory(directory: String) -> Result(Nil, DirectoryError) {
  case open_file(directory, [Read, Raw, Directory]) {
    Error(reason) -> Error(OpenFailed(write_error(reason)))
    Ok(device) -> {
      let synced = posix(sync_file(device)) |> result.map_error(SyncFailed)
      let _ = close_file(device)
      synced
    }
  }
}

/// Replace `path` through an exclusive temporary file beside it, so a reader
/// sees the old bytes or the new ones and never a part. The directory is
/// created when needed. `mode` is set before any byte is written, and `sync`
/// flushes the file before the rename. The temporary file is removed whatever
/// the outcome. This does not lock a read-modify-write; see `with_lock`.
pub fn replace(
  path: String,
  bytes: BitArray,
  sync sync: Bool,
  mode mode: Option(Int),
) -> Result(Nil, WriteError) {
  let temporary =
    path <> ".tmp." <> int.to_string(unique_integer([atom.create("positive")]))
  let _ = ensure_dir(path)
  case open_file(temporary, [Write, Binary, Exclusive]) {
    Error(reason) -> Error(write_error(reason))
    Ok(device) -> {
      let written = {
        use _ <- result.try(case mode {
          Some(mode) -> posix(change_mode(temporary, mode))
          None -> Ok(Nil)
        })
        use _ <- result.try(posix(write_file(device, bytes)))
        use _ <- result.try(case sync {
          True -> posix(sync_file(device))
          False -> Ok(Nil)
        })
        posix(rename(temporary, path))
      }
      let _ = close_file(device)
      let _ = delete_file(temporary)
      written
    }
  }
}

/// The text OTP's file module gives for a reason, such as "permission denied"
/// for `eacces`, for messages that quote a `WriteError` or an
/// `albedo_file/info` error.
pub fn describe(reason: Atom) -> String {
  characters_to_binary(format_error(reason))
}

/// Removes the file at `path`. A file that is already gone, or cannot be
/// removed, is left for the caller's next write to replace.
pub fn delete(path: String) -> Nil {
  let _ = delete_file(path)
  Nil
}

/// Ensure the parent directories of a file path exist. A failure is left for
/// the file operation that follows to report.
pub fn ensure_parent(path: String) -> Nil {
  let _ = ensure_dir(path)
  Nil
}

/// `name` joined to `directory` as one path.
@external(erlang, "filename", "join")
pub fn join(directory: String, name: String) -> String

/// The directory portion of `path`.
@external(erlang, "filename", "dirname")
pub fn dirname(path: String) -> String

/// `path` resolved to an absolute path against the working directory.
@external(erlang, "filename", "absname")
pub fn absolute(path: String) -> String

/// Whether a path names a regular file.
@external(erlang, "filelib", "is_regular")
pub fn is_regular(path: String) -> Bool

/// How long `with_lock` waits for its turn.
pub type Wait {
  /// Until the lock is granted.
  Forever
  /// At most this many milliseconds. A callback already running is not
  /// limited by it.
  Within(milliseconds: Int)
}

/// Run `run` while holding the lock on `path`, named by its absolute path, or
/// return `Error(Nil)` without running it when `wait` runs out. Caller death
/// releases the lock. Nested calls for the same path are unsupported. The lock
/// does not coordinate other OS processes. The callback owns its
/// read/merge/write policy. Do not acquire another lock from it in an
/// inconsistent order.
pub fn with_lock(path: String, wait: Wait, run: fn() -> a) -> Result(a, Nil) {
  let wait = case wait {
    Forever -> lock.Forever
    Within(milliseconds) -> lock.Within(milliseconds)
  }
  lock.hold(AlbedoFile(absolute(path)), wait, run)
}

/// The lock key, `{albedo_file, AbsolutePath}`.
type LockKey {
  AlbedoFile(path: String)
}

/// `ok` as `Ok(Nil)`, `{error, Reason}` as `Error(WriteError(Reason))`.
fn posix(outcome: Dynamic) -> Result(Nil, WriteError) {
  case outcome == atom.to_dynamic(atom.create("ok")) {
    True -> Ok(Nil)
    False ->
      decode.run(outcome, decode.at([1], decode.dynamic))
      |> result.unwrap(outcome)
      |> write_error
      |> Error
  }
}

/// A reason that is not an atom, which the raw binary file calls used here
/// do not give, reads as `unknown`.
fn write_error(reason: Dynamic) -> WriteError {
  WriteError(
    decode.run(reason, atom.decoder())
    |> result.unwrap(atom.create("unknown")),
  )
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

type File

/// `file:open` modes, which these constructors spell as Erlang atoms.
type Mode {
  Read
  Write
  Binary
  Raw
  Exclusive
  Directory
}

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "file", "format_error")
fn format_error(reason: Atom) -> Charlist

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(characters: Charlist) -> String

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

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

@external(erlang, "file", "write")
fn write_file(file: File, bytes: BitArray) -> Dynamic

@external(erlang, "file", "sync")
fn sync_file(file: File) -> Dynamic

@external(erlang, "file", "rename")
fn rename(from: String, to: String) -> Dynamic

@external(erlang, "erlang", "unique_integer")
fn unique_integer(modifiers: List(Atom)) -> Int
