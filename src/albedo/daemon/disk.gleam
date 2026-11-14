//// File system reads and deletions for daemon maintenance that prunes old
//// files under the home directory. Every failure reads as absence, so a sweep
//// skips what it cannot inspect or remove.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/list

/// What a sweep needs to know about a regular file.
pub type RegularFile {
  RegularFile(size: Int, modified_seconds: Int)
}

/// The names in `directory`, or none when it cannot be listed.
pub fn list(directory: String) -> List(String) {
  case list_dir(directory) {
    Ok(names) -> list.map(names, charlist.to_string)
    Error(_) -> []
  }
}

/// The size and POSIX modification time of a regular file. Anything else,
/// including a missing path, is `Error(Nil)`.
pub fn regular_file(path: String) -> Result(RegularFile, Nil) {
  let posix = #(atom.create("time"), atom.create("posix"))
  case read_file_info(path, [posix]) {
    Error(_) -> Error(Nil)
    Ok(info) ->
      case decode.run(info, regular_file_decoder()) {
        Ok(file) -> file
        Error(_) -> Error(Nil)
      }
  }
}

/// Fields 1, 2, and 5 of OTP's `#file_info{}` record: size, type, and mtime.
fn regular_file_decoder() -> decode.Decoder(Result(RegularFile, Nil)) {
  use size <- decode.field(1, decode.int)
  use kind <- decode.field(2, atom.decoder())
  use modified <- decode.field(5, decode.int)
  case kind == atom.create("regular") {
    True -> decode.success(Ok(RegularFile(size, modified)))
    False -> decode.success(Error(Nil))
  }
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

@external(erlang, "file", "delete")
fn delete_file(path: String) -> Dynamic

@external(erlang, "file", "del_dir")
fn del_dir(directory: String) -> Dynamic
