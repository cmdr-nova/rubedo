//// A file's revision, its size and modification time in POSIX seconds, for
//// caches that derive a value from a file once per revision. A rewrite of
//// the same size within the same second keeps its revision, so a writer
//// that replaces the file also drops what it derived.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/result

pub type Revision {
  Revision(size: Int, modified: Int)
}

/// What a path names when its revision is read.
pub type Status {
  /// A regular file at this revision.
  Regular(revision: Revision)
  /// A directory, device, or another file type.
  NotRegular
}

/// The status of `path`, following symbolic links. A path that cannot be
/// read is an error.
pub fn read(path: String) -> Result(Status, Nil) {
  use info <- result.try(
    read_file_info(path, [Time(Posix)]) |> result.replace_error(Nil),
  )
  // `#file_info{}`: the record tag, then size, type, access, atime, mtime.
  let fields = {
    use size <- decode.field(1, decode.int)
    use kind <- decode.field(2, atom.decoder())
    use modified <- decode.field(5, decode.int)
    decode.success(case kind == atom.create("regular") {
      True -> Regular(Revision(size:, modified:))
      False -> NotRegular
    })
  }
  decode.run(info, fields) |> result.replace_error(Nil)
}

/// Sets the modification time of `path` to `modified` POSIX seconds. The
/// access time becomes the current time.
pub fn set_modified(path: String, modified: Int) -> Result(Nil, Nil) {
  case
    write_file_info(path, modified_only(modified), [Time(Posix)])
    == atom.to_dynamic(atom.create("ok"))
  {
    True -> Ok(Nil)
    False -> Error(Nil)
  }
}

/// `file:write_file_info/3` leaves an `undefined` field unchanged, except
/// that an undefined access time becomes the current time.
fn modified_only(modified: Int) -> FileInfo {
  FileInfo(
    size: Undefined,
    type_: Undefined,
    access: Undefined,
    atime: Undefined,
    mtime: modified,
    ctime: Undefined,
    mode: Undefined,
    links: Undefined,
    major_device: Undefined,
    minor_device: Undefined,
    inode: Undefined,
    uid: Undefined,
    gid: Undefined,
  )
}

/// `#file_info{}` from `kernel/include/file.hrl`, which compiles to the
/// tuple `{file_info, Size, Type, ...}` this constructor spells.
type FileInfo {
  FileInfo(
    size: Unset,
    type_: Unset,
    access: Unset,
    atime: Unset,
    mtime: Int,
    ctime: Unset,
    mode: Unset,
    links: Unset,
    major_device: Unset,
    minor_device: Unset,
    inode: Unset,
    uid: Unset,
    gid: Unset,
  )
}

type Unset {
  Undefined
}

/// The `{time, posix}` option.
type InfoOption {
  Time(TimeKind)
}

type TimeKind {
  Posix
}

@external(erlang, "file", "read_file_info")
fn read_file_info(
  path: String,
  options: List(InfoOption),
) -> Result(Dynamic, Dynamic)

@external(erlang, "file", "write_file_info")
fn write_file_info(
  path: String,
  info: FileInfo,
  options: List(InfoOption),
) -> Dynamic
