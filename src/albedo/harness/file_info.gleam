//// What the file system says about a path, typed from OTP's `#file_info{}`
//// record, and the directory listing and link reads that discovery needs.
//// Times are POSIX seconds. Errors are OTP's reason atoms, such as `enoent`.

import gleam/dynamic.{type Dynamic}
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

/// What `path` names, following symbolic links.
pub fn read(path: String) -> Result(Info, Atom) {
  answer(read_file_info(path, [Time(Posix)]))
}

/// What `path` itself is: a symbolic link reports `Symlink`.
pub fn read_link(path: String) -> Result(Info, Atom) {
  answer(read_link_info(path, [Time(Posix)]))
}

/// The names in a directory, unsorted.
pub fn list(directory: String) -> Result(List(String), Atom) {
  case list_dir(directory) {
    Ok(names) -> Ok(list.map(names, charlist.to_string))
    Error(reason) -> Error(reason)
  }
}

/// Whether `reason` is the named OTP reason, such as `"enoent"`.
pub fn is(reason: Atom, name: String) -> Bool {
  reason == atom.create(name)
}

fn answer(found: Result(Dynamic, Atom)) -> Result(Info, Atom) {
  case found {
    Ok(record) ->
      Ok(Info(
        kind: kind(element(3, record)),
        size: element(2, record),
        mtime: element(6, record),
        ctime: element(7, record),
        mode: element(8, record),
        major_device: element(10, record),
        minor_device: element(11, record),
        inode: element(12, record),
      ))
    Error(reason) -> Error(reason)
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
) -> Result(Dynamic, Atom)

@external(erlang, "file", "read_link_info")
fn read_link_info(
  path: String,
  options: List(InfoOption),
) -> Result(Dynamic, Atom)

@external(erlang, "file", "list_dir")
fn list_dir(directory: String) -> Result(List(Charlist), Atom)

/// A field of the `#file_info{}` record, by 1-based tuple position.
@external(erlang, "erlang", "element")
fn element(position: Int, record: Dynamic) -> a
