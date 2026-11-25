//// What the file system says about a path, typed from OTP's `#file_info{}`
//// record, and directory listings. Times are POSIX seconds.

import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/list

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

/// The names in a directory, unsorted.
pub fn list(directory: String) -> Result(List(String), Error) {
  case list_dir(directory) {
    Ok(names) -> Ok(list.map(names, charlist.to_string))
    Error(reason) -> Error(error(reason))
  }
}

fn answer(found: Result(FileInfo, Atom)) -> Result(Info, Error) {
  case found {
    Ok(record) -> {
      let #(type_, size, mtime, ctime, mode, major_device, minor_device, inode) =
        file_info_fields(record)
      Ok(Info(
        kind: kind(type_),
        size:,
        mtime:,
        ctime:,
        mode:,
        major_device:,
        minor_device:,
        inode:,
      ))
    }
    Error(reason) -> Error(error(reason))
  }
}

fn error(reason: Atom) -> Error {
  case reason == atom.create("enoent") {
    True -> Missing
    False -> Unreadable(reason)
  }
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

@external(erlang, "file", "list_dir")
fn list_dir(directory: String) -> Result(List(Charlist), Atom)

@external(erlang, "albedo_file_info_ffi", "fields")
fn file_info_fields(
  record: FileInfo,
) -> #(Atom, Int, Int, Int, Int, Int, Int, Int)
