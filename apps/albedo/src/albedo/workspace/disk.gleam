//// Daemon file system reads: directory listings and what a path names, for
//// maintenance sweeps that prune old files and for local folder browsing.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/list

pub type Kind {
  Regular
  Directory
  Other
}

/// What a path names, following symbolic links.
pub type Info {
  Info(kind: Kind, size: Int, modified_seconds: Int)
}

/// What a sweep needs to know about a regular file.
pub type RegularFile {
  RegularFile(size: Int, modified_seconds: Int)
}

/// The names in `directory`, or none when it cannot be listed.
pub fn list(directory: String) -> List(String) {
  case names(directory) {
    Ok(names) -> names
    Error(_) -> []
  }
}

/// The names in `directory`, or the POSIX reason it cannot be listed.
pub fn names(directory: String) -> Result(List(String), String) {
  case list_dir(directory) {
    Ok(names) -> Ok(list.map(names, charlist.to_string))
    Error(reason) -> Error(reason_name(reason))
  }
}

/// The kind, size, and POSIX modification time of what `path` names. An
/// error is the POSIX reason, such as `enoent`, or `""` for any other.
pub fn info(path: String) -> Result(Info, String) {
  let posix = #(atom.create("time"), atom.create("posix"))
  case read_file_info(path, [posix]) {
    Error(reason) -> Error(reason_name(reason))
    Ok(info) ->
      case decode.run(info, info_decoder()) {
        Ok(info) -> Ok(info)
        Error(_) -> Error("")
      }
  }
}

/// What a path names itself, without following a final symbolic link, with
/// the device and inode that identify a file under every name it has.
pub type LinkInfo {
  LinkInfo(
    kind: Kind,
    size: Int,
    modified_seconds: Int,
    device: Int,
    inode: Int,
  )
}

/// `info` for the path itself. A symbolic link is `Other`.
pub fn link_info(path: String) -> Result(LinkInfo, String) {
  let posix = #(atom.create("time"), atom.create("posix"))
  case read_link_info(path, [posix]) {
    Error(reason) -> Error(reason_name(reason))
    Ok(info) ->
      case decode.run(info, link_info_decoder()) {
        Ok(info) -> Ok(info)
        Error(_) -> Error("")
      }
  }
}

/// Fields 1, 2, 5, 9, and 11 of OTP's `#file_info{}` record: size, type,
/// mtime, major_device, and inode.
fn link_info_decoder() -> decode.Decoder(LinkInfo) {
  use size <- decode.field(1, decode.int)
  use kind <- decode.field(2, kind_decoder())
  use modified <- decode.field(5, decode.int)
  use device <- decode.field(9, decode.int)
  use inode <- decode.field(11, decode.int)
  decode.success(LinkInfo(kind, size, modified, device, inode))
}

fn kind_decoder() -> decode.Decoder(Kind) {
  use kind <- decode.then(atom.decoder())
  decode.success(case atom.to_string(kind) {
    "regular" -> Regular
    "directory" -> Directory
    _ -> Other
  })
}

/// A POSIX error's name, such as `enoent`, or `""` for any other reason.
fn reason_name(reason: Dynamic) -> String {
  case decode.run(reason, atom.decoder()) {
    Ok(name) -> atom.to_string(name)
    Error(_) -> ""
  }
}

/// The size and POSIX modification time of a regular file. Anything else,
/// including a missing path, is `Error(Nil)`.
pub fn regular_file(path: String) -> Result(RegularFile, Nil) {
  case info(path) {
    Ok(Info(Regular, size, modified)) -> Ok(RegularFile(size, modified))
    _ -> Error(Nil)
  }
}

/// Fields 1, 2, and 5 of OTP's `#file_info{}` record: size, type, and mtime.
fn info_decoder() -> decode.Decoder(Info) {
  use size <- decode.field(1, decode.int)
  use kind <- decode.field(2, kind_decoder())
  use modified <- decode.field(5, decode.int)
  decode.success(Info(kind, size, modified))
}

/// Delete a file. Answers whether it was deleted.
pub fn delete(path: String) -> Bool {
  delete_file(path) == atom.to_dynamic(atom.create("ok"))
}

/// Remove `directory` when it is empty.
pub fn remove_empty_directory(directory: String) -> Nil {
  let _ = del_dir(directory)
  Nil
}

@external(erlang, "filename", "join")
pub fn join(directory: String, name: String) -> String

@external(erlang, "file", "list_dir")
fn list_dir(directory: String) -> Result(List(Charlist), Dynamic)

@external(erlang, "file", "read_file_info")
fn read_file_info(
  path: String,
  options: List(#(Atom, Atom)),
) -> Result(Dynamic, Dynamic)

@external(erlang, "file", "read_link_info")
fn read_link_info(
  path: String,
  options: List(#(Atom, Atom)),
) -> Result(Dynamic, Dynamic)

@external(erlang, "file", "delete")
fn delete_file(path: String) -> Dynamic

@external(erlang, "file", "del_dir")
fn del_dir(directory: String) -> Dynamic
