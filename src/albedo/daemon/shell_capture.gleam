//// Shell command capture files. Every function answers a readable reason
//// instead of raising: a POSIX error's name, such as `enospc`, `missing` for
//// a file that is not there, or the Erlang term of any other reason.

import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/int
import gleam/list
import gleam/result

/// Write `bytes` at `offset`, creating the file (0600) and its directories
/// (0700).
pub fn write_at(
  path: String,
  offset: Int,
  bytes: BitArray,
) -> Result(Nil, String) {
  use _ <- result.try(ensure_directory(dirname(path)))
  use device <- result.try(open(path, [Read, Write, Raw, Binary]))
  let written = {
    use _ <- result.try(checked(change_mode(path, 0o600)))
    checked(pwrite(device, offset, bytes))
  }
  let _ = close(device)
  written
}

/// At most `length` bytes from `offset`.
pub fn read_at(
  path: String,
  offset: Int,
  length: Int,
) -> Result(BitArray, String) {
  case erlang_open(path, [Read, Raw, Binary]) {
    Error(reason) -> Error(missing_or(reason))
    Ok(device) -> {
      let answer = pread(device, offset, length)
      let _ = close(device)
      case answer == atom_value("eof") {
        True -> Ok(<<>>)
        False ->
          case decode.run(answer, decode.at([1], decode.bit_array)) {
            Ok(bytes) -> Ok(bytes)
            Error(_) -> Error(error_reason(answer))
          }
      }
    }
  }
}

pub fn size(path: String) -> Result(Int, String) {
  case read_file_info(path, [Raw]) {
    Ok(info) -> {
      let assert Ok(size) = decode.run(info, decode.at([1], decode.int))
      Ok(size)
    }
    Error(reason) -> Error(missing_or(reason))
  }
}

/// The largest length up to `size` that does not end inside a UTF-8
/// sequence.
pub fn complete(path: String, size: Int) -> Result(Int, String) {
  let from = int.max(0, size - 3)
  use tail <- result.map(read_at(path, from, size - from))
  from + complete_length(tail)
}

/// The length of the longest prefix of `bytes` that does not end inside a
/// UTF-8 sequence that `bytes` cuts off.
pub fn complete_length(bytes: BitArray) -> Int {
  let length = byte_size(bytes)
  complete_from(bytes, length, length - 1)
}

fn complete_from(bytes: BitArray, length: Int, at: Int) -> Int {
  case at < 0 {
    True -> length
    False -> {
      let byte = binary_at(bytes, at)
      let width = case byte {
        _ if byte < 0x80 -> 1
        _ ->
          case
            int.bitwise_and(byte, 0xE0) == 0xC0,
            int.bitwise_and(byte, 0xF0) == 0xE0,
            int.bitwise_and(byte, 0xF8) == 0xF0
          {
            True, _, _ -> 2
            _, True, _ -> 3
            _, _, True -> 4
            _, _, _ -> 0
          }
      }
      case width {
        0 -> complete_from(bytes, length, at - 1)
        _ if at + width > length -> at
        _ -> length
      }
    }
  }
}

pub fn truncate(path: String, size: Int) -> Result(Nil, String) {
  use device <- result.try(open(path, [Read, Write, Raw, Binary]))
  let truncated = {
    use _ <- result.try(position(device, size) |> result.map_error(reason_text))
    use _ <- result.try(checked(erlang_truncate(device)))
    checked(sync_device(device))
  }
  let _ = close(device)
  truncated
}

/// Flush the file's bytes, then its directory and the directory above, so
/// both its contents and its name survive a power loss. A missing file has
/// nothing to flush.
pub fn sync(path: String) -> Result(Nil, String) {
  case is_regular(path) {
    False -> Ok(Nil)
    True -> {
      use device <- result.try(open(path, [Read, Raw]))
      let synced = checked(sync_device(device))
      let _ = close(device)
      use _ <- result.try(synced)
      let directory = dirname(path)
      use _ <- result.try(sync_directory(directory))
      sync_directory(dirname(directory))
    }
  }
}

/// A second name for an immutable capture. The new name is made durable.
pub fn link(source: String, target: String) -> Result(Nil, String) {
  let directory = dirname(target)
  use _ <- result.try(ensure_directory(directory))
  let deleted = delete(target)
  use _ <- result.try(case deleted == error_value("enoent") {
    True -> Ok(Nil)
    False -> checked(deleted)
  })
  use _ <- result.try(checked(make_link(source, target)))
  use _ <- result.try(sync_directory(directory))
  sync_directory(dirname(directory))
}

pub fn remove(path: String) -> Result(Nil, String) {
  let removed = del_dir_r(path)
  case removed == error_value("enoent") {
    True -> Ok(Nil)
    False -> checked(removed)
  }
}

/// Names in a directory. A missing directory has none.
pub fn entries(path: String) -> Result(List(String), String) {
  case list_dir(path) {
    Ok(names) -> Ok(list.map(names, charlist.to_string))
    Error(reason) ->
      case reason == atom_value("enoent") {
        True -> Ok([])
        False -> Error(reason_text(reason))
      }
  }
}

fn ensure_directory(directory: String) -> Result(Nil, String) {
  use <- bool.guard(is_dir(directory), Ok(Nil))
  use _ <- result.try(ensure_directory(dirname(directory)))
  let made = make_dir(directory)
  case made == atom_value("ok"), made == error_value("eexist") {
    True, _ -> checked(change_mode(directory, 0o700))
    _, True -> Ok(Nil)
    _, _ -> checked(made)
  }
}

fn sync_directory(directory: String) -> Result(Nil, String) {
  use device <- result.try(open(directory, [Read, Raw, Directory]))
  let synced = checked(sync_device(device))
  let _ = close(device)
  synced
}

fn open(path: String, modes: List(Mode)) -> Result(Device, String) {
  erlang_open(path, modes) |> result.map_error(reason_text)
}

/// `ok`, or the reason of `{error, Reason}`.
fn checked(answer: Dynamic) -> Result(Nil, String) {
  case answer == atom_value("ok") {
    True -> Ok(Nil)
    False -> Error(error_reason(answer))
  }
}

fn error_reason(answer: Dynamic) -> String {
  case decode.run(answer, decode.at([1], decode.dynamic)) {
    Ok(reason) -> reason_text(reason)
    Error(_) -> reason_text(answer)
  }
}

fn missing_or(reason: Dynamic) -> String {
  case reason == atom_value("enoent") {
    True -> "missing"
    False -> reason_text(reason)
  }
}

fn reason_text(reason: Dynamic) -> String {
  case decode.run(reason, atom.decoder()) {
    Ok(name) -> atom.to_string(name)
    Error(_) -> characters_to_binary(format("~p", [reason]))
  }
}

fn atom_value(name: String) -> Dynamic {
  atom.to_dynamic(atom.create(name))
}

fn error_value(name: String) -> Dynamic {
  to_dynamic(#(atom.create("error"), atom.create(name)))
}

type Device

/// `file` options, as the atoms they compile to.
type Mode {
  Read
  Write
  Raw
  Binary
  Directory
}

@external(erlang, "file", "open")
fn erlang_open(path: String, modes: List(Mode)) -> Result(Device, Dynamic)

@external(erlang, "file", "close")
fn close(device: Device) -> Dynamic

@external(erlang, "file", "pwrite")
fn pwrite(device: Device, offset: Int, bytes: BitArray) -> Dynamic

@external(erlang, "file", "pread")
fn pread(device: Device, offset: Int, length: Int) -> Dynamic

@external(erlang, "file", "position")
fn position(device: Device, at: Int) -> Result(Int, Dynamic)

@external(erlang, "file", "truncate")
fn erlang_truncate(device: Device) -> Dynamic

@external(erlang, "file", "sync")
fn sync_device(device: Device) -> Dynamic

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

@external(erlang, "file", "read_file_info")
fn read_file_info(path: String, options: List(Mode)) -> Result(Dynamic, Dynamic)

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic

@external(erlang, "file", "make_link")
fn make_link(source: String, target: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "list_dir")
fn list_dir(path: String) -> Result(List(Charlist), Dynamic)

@external(erlang, "filelib", "is_regular")
fn is_regular(path: String) -> Bool

@external(erlang, "filelib", "is_dir")
fn is_dir(path: String) -> Bool

@external(erlang, "filename", "dirname")
fn dirname(path: String) -> String

@external(erlang, "erlang", "byte_size")
fn byte_size(bytes: BitArray) -> Int

@external(erlang, "binary", "at")
fn binary_at(bytes: BitArray, at: Int) -> Int

@external(erlang, "io_lib", "format")
fn format(template: String, arguments: List(Dynamic)) -> Dynamic

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(characters: Dynamic) -> String

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic
