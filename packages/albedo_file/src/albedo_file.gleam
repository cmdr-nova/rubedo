//// Files by path: whole and bounded reads, canonicalization and root-contained
//// bounded reads, direct and atomic replacement writes (through a temporary
//// file with its mode set before any byte is written), directory and path
//// helpers, and a lock per path that serializes callers within the VM. Callers
//// own decoding, file names, and error messages. `albedo_file/info` describes
//// a path and lists a directory, and `albedo_file/revision` reads and sets a
//// file's size and modification time.

import albedo_file/info
import albedo_process/lock
import albedo_protect
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const max_link_hops = 40

/// Read the entire file as bytes. Any file error, including absence, is
/// `Error(Nil)`; the caller supplies a useful diagnostic and decodes the bytes.
pub fn read(path: String) -> Result(BitArray, Nil) {
  read_file(path) |> result.replace_error(Nil)
}

/// Read the entire file as bytes, keeping the POSIX failure kind.
pub fn read_detailed(path: String) -> Result(BitArray, info.Error) {
  case read_file(path) {
    Ok(bytes) -> Ok(bytes)
    Error(reason) -> Error(info_error(reason))
  }
}

/// Read the target stored in the symbolic link at `path` as UTF-8 text.
/// Returns `Unreadable(eilseq)` when the link target is not valid UTF-8.
pub fn read_link(path: String) -> Result(String, info.Error) {
  use bytes <- result.try(read_link_bytes(path))
  bit_array.to_string(bytes)
  |> result.replace_error(info.Unreadable(atom.create("eilseq")))
}

/// Read the raw target bytes stored in the symbolic link at `path`, preserving
/// non-UTF-8 targets as raw bytes under both UTF-8 and Latin-1 native filename
/// encodings.
pub fn read_link_bytes(path: String) -> Result(BitArray, info.Error) {
  case read_link_raw(path) {
    Error(reason) -> Error(info_error(reason))
    Ok(target) ->
      case decode.run(target, decode.bit_array) {
        Ok(bytes) -> Ok(bytes)
        Error(_) ->
          case is_list(target) {
            False -> Error(info.Unreadable(atom.create("eilseq")))
            True -> {
              let converted = case
                native_name_encoding() == atom.create("latin1")
              {
                True -> {
                  let latin1 = atom.create("latin1")
                  characters_to_binary_encoding(target, latin1, latin1)
                }
                False -> characters_to_binary_dynamic(target)
              }
              case decode.run(converted, decode.bit_array) {
                Ok(bytes) -> Ok(bytes)
                Error(_) -> Error(info.Unreadable(atom.create("eilseq")))
              }
            }
          }
      }
  }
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

/// Read the next positive byte count. Empty bytes mark EOF. The reader is
/// valid only inside the callback and on the process that opened it.
pub type Reader =
  fn(Int) -> Result(BitArray, Nil)

/// Run a sequential read on one raw descriptor. Set read_ahead to 0 to
/// disable buffering. The descriptor closes even if the callback raises.
pub fn with_reader(
  path: String,
  read_ahead read_ahead: Int,
  open_error open_error: e,
  run run: fn(Reader) -> Result(a, e),
) -> Result(a, e) {
  use <- bool.guard(read_ahead < 0, Error(open_error))
  let modes = case read_ahead {
    0 -> [Read, Binary, Raw]
    _ -> [Read, Binary, Raw, ReadAhead(read_ahead)]
  }
  use file <- result.try(
    open_file(path, modes) |> result.replace_error(open_error),
  )
  albedo_protect.finally(run: fn() { run(read_chunk(file, _)) }, after: fn() {
    close_file(file)
  })
}

fn read_chunk(file: File, size: Int) -> Result(BitArray, Nil) {
  case size > 0 {
    False -> Error(Nil)
    True -> {
      let answer = file_read(file, size)
      case answer == atom.to_dynamic(atom.create("eof")) {
        True -> Ok(<<>>)
        False -> decode.run(answer, ok_bytes()) |> result.replace_error(Nil)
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
          Some(mode) -> posix(change_file_mode(temporary, mode))
          None -> Ok(Nil)
        })
        use _ <- result.try(posix(write_file(device, bytes)))
        use _ <- result.try(case sync {
          True -> posix(sync_file(device))
          False -> Ok(Nil)
        })
        posix(rename_file(temporary, path))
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

/// Remove the file at `path`, reporting any POSIX error.
pub fn remove(path: String) -> Result(Nil, WriteError) {
  posix(delete_file(path))
}

/// Remove the empty directory at `directory`.
pub fn delete_directory(directory: String) -> Result(Nil, WriteError) {
  posix(del_dir(directory))
}

/// Ensure the parent directories of a file path exist. A failure is left for
/// the file operation that follows to report.
pub fn ensure_parent(path: String) -> Nil {
  let _ = ensure_dir(path)
  Nil
}

/// Write `bytes` directly to `path`, creating or truncating the file.
pub fn write(path: String, bytes: BitArray) -> Result(Nil, WriteError) {
  posix(write_file_bytes(path, bytes))
}

/// Write `bytes` directly to `path` and sync it to storage before closing.
pub fn write_synced(path: String, bytes: BitArray) -> Result(Nil, WriteError) {
  posix(write_file_modes(path, bytes, [Write, Sync]))
}

/// Create `path` exclusively with `bytes`, failing with `eexist` if it already
/// exists.
pub fn create_exclusive(
  path: String,
  bytes: BitArray,
) -> Result(Nil, WriteError) {
  posix(write_file_modes(path, bytes, [Exclusive]))
}

/// Append `bytes` to `path`, creating the file if it does not exist.
pub fn append(path: String, bytes: BitArray) -> Result(Nil, WriteError) {
  posix(write_file_modes(path, bytes, [Append]))
}

/// Create a hard link at `new` pointing to `existing`.
pub fn make_link(existing: String, new: String) -> Result(Nil, WriteError) {
  posix(make_hard_link(existing, new))
}

/// Create a symbolic link at `new` pointing to `existing`.
pub fn make_symlink(existing: String, new: String) -> Result(Nil, WriteError) {
  posix(make_sym_link(existing, new))
}

/// Ensure `directory` and all missing parent directories exist.
pub fn ensure_directory(directory: String) -> Result(Nil, WriteError) {
  posix(ensure_path(directory))
}

/// Ensure the parent directories of `path` exist.
pub fn make_parent(path: String) -> Result(Nil, WriteError) {
  posix(ensure_dir(path))
}

/// Exclusively create `directory`, failing with `eexist` if it already exists.
pub fn make_directory(directory: String) -> Result(Nil, WriteError) {
  posix(make_dir(directory))
}

/// Set the POSIX permission mode bits of `path`.
pub fn change_mode(path: String, mode: Int) -> Result(Nil, WriteError) {
  posix(change_file_mode(path, mode))
}

/// Rename or move `from` to `to`.
pub fn move(from: String, to: String) -> Result(Nil, WriteError) {
  posix(rename_file(from, to))
}

/// Copy file contents from `from` to `to`.
pub fn copy(from: String, to: String) -> Result(Nil, WriteError) {
  case copy_file(from, to) {
    Ok(_) -> Ok(Nil)
    Error(reason) -> Error(write_error(reason))
  }
}

/// Remove `path` and, if it is a directory, all of its contents recursively.
pub fn delete_tree(path: String) -> Result(Nil, WriteError) {
  posix(del_dir_r(path))
}

/// `name` joined to `directory` as one path.
@external(erlang, "filename", "join")
pub fn join(directory: String, name: String) -> String

/// All `parts` joined into one path, or `""` when `parts` is empty.
pub fn join_all(parts: List(String)) -> String {
  case parts {
    [] -> ""
    _ -> join_list(parts)
  }
}

/// The directory portion of `path`.
@external(erlang, "filename", "dirname")
pub fn dirname(path: String) -> String

/// The final component of `path`.
@external(erlang, "filename", "basename")
pub fn basename(path: String) -> String

/// The final component of `path`, with a trailing `extension` stripped when
/// present.
@external(erlang, "filename", "basename")
pub fn basename_without(path: String, extension: String) -> String

/// The file extension of `path`, including the leading `.`, or `""`.
@external(erlang, "filename", "extension")
pub fn extension(path: String) -> String

/// `path` with its file extension stripped.
@external(erlang, "filename", "rootname")
pub fn rootname(path: String) -> String

/// `path` with a trailing `extension` stripped when present.
@external(erlang, "filename", "rootname")
pub fn rootname_without(path: String, extension: String) -> String

/// `path` split into its path components.
@external(erlang, "filename", "split")
pub fn split(path: String) -> List(String)

/// `path` resolved to an absolute path against the working directory.
@external(erlang, "filename", "absname")
pub fn absolute(path: String) -> String

/// `path` resolved to an absolute path against `directory`.
@external(erlang, "filename", "absname")
pub fn absolute_from(path: String, directory: String) -> String

/// Whether `path` is an absolute path.
pub fn is_absolute(path: String) -> Bool {
  pathtype(path) == atom.create("absolute")
}

/// Whether `path` is a relative path.
pub fn is_relative(path: String) -> Bool {
  pathtype(path) == atom.create("relative")
}

/// Whether `path` names a regular file.
@external(erlang, "filelib", "is_regular")
pub fn is_regular(path: String) -> Bool

/// Whether `path` names an existing directory (following symbolic links).
@external(erlang, "filelib", "is_dir")
pub fn is_directory(path: String) -> Bool

/// Whether `path` names an existing regular file or directory (per
/// `filelib:is_file/1`, following symbolic links).
@external(erlang, "filelib", "is_file")
pub fn is_file(path: String) -> Bool

/// Failures from root-contained path resolution and bounded reads.
pub type ContainedError {
  OutsideRoot
  Missing
  NotRegular
  TooLarge
  Unreadable(reason: Atom)
}

/// Resolve `path` to a canonical absolute path with `.`, `..`, and symbolic
/// links resolved one component at a time (up to 40 symlink hops).
pub fn canonicalize(path: String) -> Result(String, info.Error) {
  case path == "", string.contains(path, "\u{0}") {
    True, _ -> Error(info.Missing)
    _, True -> Error(info.Unreadable(atom.create("einval")))
    False, False -> {
      let #(root, parts) = split_absolute(absolute(path))
      let parts = case path != "/" && string.ends_with(path, "/") {
        True -> list.append(parts, ["."])
        False -> parts
      }
      canonical_parts(root, parts, max_link_hops)
    }
  }
}

/// Resolve `path` relative to `root`, verifying that every component and
/// symbolic link remains inside the canonical `root` and names a regular file.
pub fn resolve_within(
  root: String,
  path: String,
) -> Result(String, ContainedError) {
  case path == "", is_absolute(path), string.contains(path, "\u{0}") {
    True, _, _ -> Error(NotRegular)
    _, True, _ -> Error(OutsideRoot)
    _, _, True -> Error(Unreadable(atom.create("einval")))
    False, False, False -> {
      use canonical_root <- result.try(
        canonicalize(root) |> result.map_error(contained_info_error),
      )
      use root_info <- result.try(
        info.read_link(canonical_root)
        |> result.map_error(contained_info_error),
      )
      case root_info.kind {
        info.Directory -> {
          use target_path <- result.try(resolve_within_parts(
            canonical_root,
            canonical_root,
            split_path(path),
            max_link_hops,
          ))
          case
            target_path != canonical_root
            && is_within_root(canonical_root, target_path)
          {
            True -> Ok(target_path)
            False -> Error(OutsideRoot)
          }
        }
        _ -> Error(NotRegular)
      }
    }
  }
}

/// Resolve `path` within `root` and read up to `limit` bytes, returning
/// `TooLarge` if the file exceeds `limit`.
///
/// The canonical target is opened relative to directory descriptors with
/// no-follow and nonblocking flags. Only the checked regular file is read.
pub fn read_within(
  root: String,
  path: String,
  limit: Int,
) -> Result(BitArray, ContainedError) {
  read_within_racing(
    root,
    path,
    limit,
    open_wait_ms,
    fn() { Nil },
    fn() { Nil },
    fn() { Nil },
  )
}

/// How long `read_within` waits for its walk, open, checks and read.
const open_wait_ms = 10_000

/// Exposes the path check and open boundaries to filesystem tests.
@internal
pub fn read_within_racing(
  root: String,
  path: String,
  limit: Int,
  wait: Int,
  after_walk: fn() -> Nil,
  before_open: fn() -> Nil,
  after_open: fn() -> Nil,
) -> Result(BitArray, ContainedError) {
  case limit < 0 {
    True -> Error(Unreadable(atom.create("einval")))
    False ->
      within(wait, fn() {
        use canonical_root <- result.try(
          canonicalize(root) |> result.map_error(contained_info_error),
        )
        use checked_root <- result.try(
          info.read_link(canonical_root)
          |> result.map_error(contained_info_error),
        )
        use #(target, checked) <- result.try(contained_regular(
          canonical_root,
          path,
          after_walk,
        ))
        before_open()
        let opened =
          open_contained([
            canonical_root,
            target,
            int.to_string(checked_root.major_device),
            int.to_string(checked_root.inode),
            int.to_string(checked.major_device),
            int.to_string(checked.inode),
            int.to_string(limit),
            int.to_string(wait),
          ])
        after_open()
        use bytes <- result.try(result.map_error(opened, contained_open_error))
        use #(again, rechecked) <- result.try(
          contained_regular(canonical_root, path, fn() { Nil }),
        )
        case
          again == target
          && checked.major_device == rechecked.major_device
          && checked.inode == rechecked.inode
        {
          True -> Ok(bytes)
          False -> Error(OutsideRoot)
        }
      })
  }
}

/// `run` in a process of its own, or `Unreadable(etimedout)` when it has not
/// answered within `wait`. The process owns the helper port. The helper also has its own deadline.
fn within(
  wait: Int,
  run: fn() -> Result(BitArray, ContainedError),
) -> Result(BitArray, ContainedError) {
  let reply = process.new_subject()
  let worker = process.spawn_unlinked(fn() { process.send(reply, run()) })
  let monitor = process.monitor(worker)
  let answer =
    process.new_selector()
    |> process.select(reply)
    |> process.select_specific_monitor(monitor, fn(_) {
      Error(Unreadable(atom.create("eio")))
    })
    |> process.selector_receive(wait)
  process.demonitor_process(monitor)
  case answer {
    Ok(answer) -> answer
    Error(Nil) -> {
      process.kill(worker)
      // An answer sent just before the kill.
      let _ = process.receive(reply, 0)
      Error(Unreadable(atom.create("etimedout")))
    }
  }
}

@external(erlang, "albedo_file_contained_ffi", "read")
fn open_contained(args: List(String)) -> Result(BitArray, Atom)

fn contained_open_error(reason: Atom) -> ContainedError {
  case atom.to_string(reason) {
    "outside_root" -> OutsideRoot
    "not_regular" -> NotRegular
    "too_large" -> TooLarge
    "enoent" -> Missing
    _ -> Unreadable(reason)
  }
}

/// The canonical path `path` names within `root` and what that path itself
/// is, which must be a regular file. `after_walk` runs between the two.
fn contained_regular(
  root: String,
  path: String,
  after_walk: fn() -> Nil,
) -> Result(#(String, info.Info), ContainedError) {
  use target <- result.try(resolve_within(root, path))
  after_walk()
  use found <- result.try(
    info.read_link(target) |> result.map_error(contained_info_error),
  )
  case found.kind {
    info.Regular -> Ok(#(target, found))
    // A link here was swapped in after the walk saw a regular file.
    info.Symlink -> Error(OutsideRoot)
    _ -> Error(NotRegular)
  }
}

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
  WriteError(decode_atom_reason(reason))
}

fn info_error(reason: Dynamic) -> info.Error {
  let atom_reason = decode_atom_reason(reason)
  case atom_reason == atom.create("enoent") {
    True -> info.Missing
    False -> info.Unreadable(atom_reason)
  }
}

fn decode_atom_reason(reason: Dynamic) -> Atom {
  decode.run(reason, atom.decoder())
  |> result.unwrap(atom.create("unknown"))
}

fn contained_info_error(err: info.Error) -> ContainedError {
  case err {
    info.Missing -> Missing
    info.Unreadable(reason) -> Unreadable(reason)
  }
}

fn split_path(path: String) -> List(String) {
  case path != "/" && string.ends_with(path, "/") {
    True -> list.append(split(path), ["."])
    False -> split(path)
  }
}

fn split_absolute(path: String) -> #(String, List(String)) {
  case split_path(path) {
    ["/", ..rest] -> #("/", rest)
    [head, ..rest] -> #(head, rest)
    [] -> #("/", [])
  }
}

fn is_within_root(canonical_root: String, candidate: String) -> Bool {
  candidate == canonical_root
  || canonical_root == "/"
  || string.starts_with(candidate, canonical_root <> "/")
}

fn is_strict_ancestor(candidate: String, canonical_root: String) -> Bool {
  candidate == "/" || string.starts_with(canonical_root, candidate <> "/")
}

fn canonical_parts(
  current: String,
  parts: List(String),
  hops: Int,
) -> Result(String, info.Error) {
  case parts {
    [] ->
      case current == "/" {
        True ->
          case info.read_link("/") {
            Ok(_) -> Ok("/")
            Error(err) -> Error(err)
          }
        False -> Ok(current)
      }
    ["", ..rest] | [".", ..rest] -> canonical_parts(current, rest, hops)
    ["..", ..rest] -> canonical_parts(dirname(current), rest, hops)
    [name, ..rest] -> {
      let candidate = join(current, name)
      case info.read_link(candidate) {
        Error(err) -> Error(err)
        Ok(info.Info(kind: info.Symlink, ..)) ->
          case hops <= 0 {
            True -> Error(info.Unreadable(atom.create("eloop")))
            False -> {
              use target <- result.try(read_link(candidate))
              follow_canonical_link(current, target, rest, hops - 1)
            }
          }
        Ok(info.Info(kind: info.Directory, ..)) ->
          case rest {
            [] -> Ok(candidate)
            _ -> canonical_parts(candidate, rest, hops)
          }
        Ok(_) ->
          case rest {
            [] -> Ok(candidate)
            _ -> Error(info.Unreadable(atom.create("enotdir")))
          }
      }
    }
  }
}

fn follow_canonical_link(
  current: String,
  target: String,
  rest: List(String),
  hops: Int,
) -> Result(String, info.Error) {
  case target == "", string.contains(target, "\u{0}") {
    True, _ -> Error(info.Missing)
    _, True -> Error(info.Unreadable(atom.create("einval")))
    False, False -> {
      let #(base, target_parts) = case is_absolute(target) {
        True -> split_absolute(target)
        False -> #(current, split_path(target))
      }
      canonical_parts(base, list.append(target_parts, rest), hops)
    }
  }
}

fn resolve_within_parts(
  canonical_root: String,
  current: String,
  parts: List(String),
  hops: Int,
) -> Result(String, ContainedError) {
  case parts {
    [] -> Error(NotRegular)
    ["", ..rest] | [".", ..rest] ->
      resolve_within_parts(canonical_root, current, rest, hops)
    ["..", ..rest] ->
      case current == canonical_root {
        True -> Error(OutsideRoot)
        False ->
          resolve_within_parts(canonical_root, dirname(current), rest, hops)
      }
    [name, ..rest] -> {
      let candidate = join(current, name)
      case info.read_link(candidate) {
        Error(err) -> Error(contained_info_error(err))
        Ok(info.Info(kind: info.Symlink, ..)) ->
          case hops <= 0 {
            True -> Error(Unreadable(atom.create("eloop")))
            False -> {
              use target <- result.try(
                read_link(candidate) |> result.map_error(contained_info_error),
              )
              follow_within_link(
                canonical_root,
                current,
                target,
                rest,
                hops - 1,
              )
            }
          }
        Ok(found) -> step_resolved(canonical_root, candidate, found, rest, hops)
      }
    }
  }
}

fn step_resolved(
  canonical_root: String,
  candidate: String,
  found: info.Info,
  rest: List(String),
  hops: Int,
) -> Result(String, ContainedError) {
  case found.kind {
    info.Directory ->
      case rest {
        [] -> Error(NotRegular)
        _ -> resolve_within_parts(canonical_root, candidate, rest, hops)
      }
    info.Regular ->
      case rest {
        [] -> Ok(candidate)
        _ -> Error(Unreadable(atom.create("enotdir")))
      }
    _ ->
      case rest {
        [] -> Error(NotRegular)
        _ -> Error(Unreadable(atom.create("enotdir")))
      }
  }
}

fn follow_within_link(
  canonical_root: String,
  current: String,
  target: String,
  rest: List(String),
  hops: Int,
) -> Result(String, ContainedError) {
  case target == "", string.contains(target, "\u{0}") {
    True, _ -> Error(Missing)
    _, True -> Error(Unreadable(atom.create("einval")))
    False, False ->
      case is_absolute(target) {
        False ->
          resolve_within_parts(
            canonical_root,
            current,
            list.append(split_path(target), rest),
            hops,
          )
        True -> {
          let #(base, target_parts) = split_absolute(target)
          resolve_abs_to_root(canonical_root, base, target_parts, rest, hops)
        }
      }
  }
}

/// Walk an absolute symlink target down the ancestor prefix of `canonical_root`.
/// Once it reaches `canonical_root`, remaining components stay bounded inside
/// `canonical_root`; any non-symlink branch outside the ancestor chain is
/// rejected immediately as `OutsideRoot`.
fn resolve_abs_to_root(
  canonical_root: String,
  current: String,
  target_parts: List(String),
  after_parts: List(String),
  hops: Int,
) -> Result(String, ContainedError) {
  case current == canonical_root {
    True ->
      resolve_within_parts(
        canonical_root,
        canonical_root,
        list.append(target_parts, after_parts),
        hops,
      )
    False ->
      case target_parts {
        [] -> Error(OutsideRoot)
        ["", ..rest] | [".", ..rest] ->
          resolve_abs_to_root(canonical_root, current, rest, after_parts, hops)
        ["..", ..rest] ->
          resolve_abs_to_root(
            canonical_root,
            dirname(current),
            rest,
            after_parts,
            hops,
          )
        [name, ..rest] -> {
          let candidate = join(current, name)
          case info.read_link(candidate) {
            Error(err) ->
              case is_strict_ancestor(candidate, canonical_root) {
                True -> Error(contained_info_error(err))
                False -> Error(OutsideRoot)
              }
            Ok(info.Info(kind: info.Symlink, ..)) ->
              case hops <= 0 {
                True -> Error(Unreadable(atom.create("eloop")))
                False -> {
                  use next_target <- result.try(
                    read_link(candidate)
                    |> result.map_error(contained_info_error),
                  )
                  case
                    next_target == "",
                    string.contains(next_target, "\u{0}")
                  {
                    True, _ -> Error(Missing)
                    _, True -> Error(Unreadable(atom.create("einval")))
                    False, False -> {
                      let #(base, next_parts) = case is_absolute(next_target) {
                        True -> split_absolute(next_target)
                        False -> #(current, split_path(next_target))
                      }
                      resolve_abs_to_root(
                        canonical_root,
                        base,
                        list.append(next_parts, rest),
                        after_parts,
                        hops - 1,
                      )
                    }
                  }
                }
              }
            Ok(info.Info(kind: info.Directory, ..)) ->
              case
                candidate == canonical_root
                || is_strict_ancestor(candidate, canonical_root)
              {
                True ->
                  resolve_abs_to_root(
                    canonical_root,
                    candidate,
                    rest,
                    after_parts,
                    hops,
                  )
                False -> Error(OutsideRoot)
              }
            Ok(_) -> Error(OutsideRoot)
          }
        }
      }
  }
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

/// `file:open` and `file:write_file` modes, spelled as Erlang atoms.
type Mode {
  ReadAhead(Int)
  Read
  Write
  Binary
  Raw
  Exclusive
  Directory
  Append
  Sync
}

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "file", "read_link_all")
fn read_link_raw(path: String) -> Result(Dynamic, Dynamic)

@external(erlang, "file", "format_error")
fn format_error(reason: Atom) -> Charlist

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(characters: Charlist) -> String

@external(erlang, "file", "native_name_encoding")
fn native_name_encoding() -> Atom

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary_dynamic(data: Dynamic) -> Dynamic

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary_encoding(
  data: Dynamic,
  in_encoding: Atom,
  out_encoding: Atom,
) -> Dynamic

@external(erlang, "erlang", "is_list")
fn is_list(value: Dynamic) -> Bool

@external(erlang, "filename", "join")
fn join_list(parts: List(String)) -> String

@external(erlang, "filename", "pathtype")
fn pathtype(path: String) -> Atom

@external(erlang, "filelib", "ensure_path")
fn ensure_path(directory: String) -> Dynamic

@external(erlang, "filelib", "ensure_dir")
fn ensure_dir(path: String) -> Dynamic

@external(erlang, "file", "make_dir")
fn make_dir(directory: String) -> Dynamic

@external(erlang, "file", "delete")
fn delete_file(path: String) -> Dynamic

@external(erlang, "file", "del_dir")
fn del_dir(directory: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "file", "make_link")
fn make_hard_link(existing: String, new: String) -> Dynamic

@external(erlang, "file", "make_symlink")
fn make_sym_link(existing: String, new: String) -> Dynamic

@external(erlang, "file", "open")
fn open_file(path: String, modes: List(Mode)) -> Result(File, Dynamic)

@external(erlang, "file", "close")
fn close_file(file: File) -> Dynamic

@external(erlang, "file", "read")
fn file_read(file: File, size: Int) -> Dynamic

@external(erlang, "file", "pread")
fn pread(file: File, at: Int, size: Int) -> Dynamic

@external(erlang, "file", "change_mode")
fn change_file_mode(path: String, mode: Int) -> Dynamic

@external(erlang, "file", "write")
fn write_file(file: File, bytes: BitArray) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file_bytes(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file_modes(path: String, bytes: BitArray, modes: List(Mode)) -> Dynamic

@external(erlang, "file", "sync")
fn sync_file(file: File) -> Dynamic

@external(erlang, "file", "rename")
fn rename_file(from: String, to: String) -> Dynamic

@external(erlang, "file", "copy")
fn copy_file(from: String, to: String) -> Result(Int, Dynamic)

@external(erlang, "erlang", "unique_integer")
fn unique_integer(modifiers: List(Atom)) -> Int
