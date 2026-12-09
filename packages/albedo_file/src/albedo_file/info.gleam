//// What the file system says about a path, typed from OTP's `#file_info{}`
//// record, and directory listings. Times are POSIX seconds.

import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/list
import gleam/result

pub type Kind {
  Regular
  Directory
  Symlink
  Device
  Other
}

pub type Info {
  Info(
    kind: Kind,
    size: Int,
    mtime: Int,
    ctime: Int,
    mode: Int,
    major_device: Int,
    minor_device: Int,
    inode: Int,
    uid: Int,
  )
}

/// Why a path could not be inspected.
pub type Error {
  /// Nothing exists at the path, OTP's `enoent`.
  Missing
  /// Any other reason OTP's file module gave, such as `eacces` or `enotdir`.
  Unreadable(reason: Atom)
}

/// OTP's reason atom for `error`: `enoent` for `Missing`.
pub fn reason(error: Error) -> Atom {
  case error {
    Missing -> atom.create("enoent")
    Unreadable(reason) -> reason
  }
}

/// What `path` names, following symbolic links.
pub fn read(path: String) -> Result(Info, Error) {
  answer(read_file_info(path, [Time(Posix)]))
}

/// What `path` itself is: a symbolic link reports `Symlink`, not what it
/// points to.
pub fn read_link(path: String) -> Result(Info, Error) {
  answer(read_link_info(path, [Time(Posix)]))
}

/// What an open file is, through its descriptor rather than a name. `handle`
/// is the raw device `file:open` returned, which only `albedo_file` holds;
/// `file:read_file_info` reads such a device with `fstat`.
@internal
pub fn read_handle(handle: handle) -> Result(Info, Error) {
  answer(read_handle_info(handle, [Time(Posix)]))
}

/// The names in a directory, unsorted. Entries whose bytes are not valid UTF-8
/// are skipped so one unencodable entry does not hide the rest.
pub fn list(directory: String) -> Result(List(String), Error) {
  case list_dir_all(directory) {
    Ok(entries) -> Ok(list.filter_map(entries, decode_entry))
    Error(reason) -> Error(error(decode_reason(reason)))
  }
}

/// Every name in a directory, unsorted. Fails with `Unreadable(eilseq)` if any
/// entry is not valid UTF-8, rather than skipping it.
pub fn list_strict(directory: String) -> Result(List(String), Error) {
  case list_dir_all(directory) {
    Ok(entries) ->
      list.try_map(entries, decode_entry)
      |> result.replace_error(Unreadable(atom.create("eilseq")))
    Error(reason) -> Error(error(decode_reason(reason)))
  }
}

fn decode_entry(entry: Dynamic) -> Result(String, Nil) {
  case decode.run(entry, decode.bit_array) {
    Ok(bytes) -> bit_array.to_string(bytes)
    Error(_) -> decode_entry_charlist(entry)
  }
}

fn decode_entry_charlist(entry: Dynamic) -> Result(String, Nil) {
  use <- bool.guard(when: !is_list(entry), return: Error(Nil))
  let converted = case native_name_encoding() == atom.create("latin1") {
    True -> {
      let latin1 = atom.create("latin1")
      characters_to_binary_encoding(entry, latin1, latin1)
    }
    False -> characters_to_binary(entry)
  }
  use bytes <- result.try(
    decode.run(converted, decode.bit_array) |> result.replace_error(Nil),
  )
  bit_array.to_string(bytes)
}

fn decode_reason(reason: Dynamic) -> Atom {
  decode.run(reason, atom.decoder())
  |> result.unwrap(atom.create("unknown"))
}

fn answer(found: Result(FileInfo, Atom)) -> Result(Info, Error) {
  case found {
    Ok(record) -> {
      let #(
        type_,
        size,
        mtime,
        ctime,
        mode,
        major_device,
        minor_device,
        inode,
        uid,
      ) = file_info_fields(record)
      Ok(Info(
        kind: kind(type_),
        size:,
        mtime:,
        ctime:,
        mode:,
        major_device:,
        minor_device:,
        inode:,
        uid:,
      ))
    }
    Error(reason) -> Error(error(reason))
  }
}

fn error(reason: Atom) -> Error {
  use <- bool.guard(when: reason == atom.create("enoent"), return: Missing)
  Unreadable(reason)
}

fn kind(name: Atom) -> Kind {
  case atom.to_string(name) {
    "regular" -> Regular
    "directory" -> Directory
    "symlink" -> Symlink
    "device" -> Device
    _ -> Other
  }
}

/// OTP's `#file_info{}` record.
type FileInfo

/// `file:read_file_info` options, spelled as OTP's `{time, posix}`.
type InfoOption {
  Time(TimeFormat)
}

type TimeFormat {
  Posix
}

@external(erlang, "file", "read_file_info")
fn read_file_info(
  path: String,
  options: List(InfoOption),
) -> Result(FileInfo, Atom)

@external(erlang, "file", "read_link_info")
fn read_link_info(
  path: String,
  options: List(InfoOption),
) -> Result(FileInfo, Atom)

@external(erlang, "file", "read_file_info")
fn read_handle_info(
  handle: handle,
  options: List(InfoOption),
) -> Result(FileInfo, Atom)

@external(erlang, "file", "list_dir_all")
fn list_dir_all(directory: String) -> Result(List(Dynamic), Dynamic)

@external(erlang, "file", "native_name_encoding")
fn native_name_encoding() -> Atom

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(data: Dynamic) -> Dynamic

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary_encoding(
  data: Dynamic,
  in_encoding: Atom,
  out_encoding: Atom,
) -> Dynamic

@external(erlang, "erlang", "is_list")
fn is_list(value: Dynamic) -> Bool

@external(erlang, "albedo_file_info_ffi", "fields")
fn file_info_fields(
  record: FileInfo,
) -> #(Atom, Int, Int, Int, Int, Int, Int, Int, Int)
