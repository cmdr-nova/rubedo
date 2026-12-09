//// Native Erlang `Charlist` path and filesystem operations.
////
//// Under a `C` / Latin-1 locale, OTP returns filesystem paths from `code` and
//// `filelib` as raw-byte charlists. Converting those charlists through UTF-8
//// `String` re-encodes bytes `>= 0x80` and corrupts the path on disk. Callers
//// such as `boot_code` keep native charlists intact through these bindings.

import albedo_file.{type WriteError, WriteError}
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/result

@external(erlang, "filename", "join")
pub fn join(directory: Charlist, name: Charlist) -> Charlist

@external(erlang, "filename", "join")
pub fn join_all(parts: List(Charlist)) -> Charlist

@external(erlang, "filename", "split")
pub fn split(path: Charlist) -> List(Charlist)

@external(erlang, "filename", "dirname")
pub fn dirname(path: Charlist) -> Charlist

@external(erlang, "filename", "basename")
pub fn basename(path: Charlist) -> Charlist

@external(erlang, "filename", "basename")
pub fn basename_without(path: Charlist, extension: Charlist) -> Charlist

@external(erlang, "filelib", "is_dir")
pub fn is_directory(path: Charlist) -> Bool

/// Read Erlang terms from a trusted OTP resource file.
@external(erlang, "file", "consult")
pub fn consult(path: Charlist) -> Result(List(Dynamic), Dynamic)

/// Create every missing parent directory of `path`.
pub fn make_parent(path: Charlist) -> Result(Nil, WriteError) {
  unit_result(ensure_dir(path))
}

/// Remove `path` and everything beneath it.
pub fn delete_tree(path: Charlist) -> Result(Nil, WriteError) {
  unit_result(del_dir_r(path))
}

/// Create a hard link at `new` pointing to `existing`.
pub fn make_link(existing: Charlist, new: Charlist) -> Result(Nil, WriteError) {
  unit_result(make_hard_link(existing, new))
}

/// Create a symbolic link at `new` pointing to `existing`.
pub fn make_symlink(
  existing: Charlist,
  new: Charlist,
) -> Result(Nil, WriteError) {
  unit_result(make_sym_link(existing, new))
}

fn unit_result(outcome: Dynamic) -> Result(Nil, WriteError) {
  use <- bool.guard(
    when: outcome == atom.to_dynamic(atom.create("ok")),
    return: Ok(Nil),
  )
  decode.run(outcome, error_reason())
  |> result.unwrap(atom.create("unknown"))
  |> WriteError
  |> Error
}

fn error_reason() -> decode.Decoder(Atom) {
  use tag <- decode.field(0, atom.decoder())
  use reason <- decode.field(1, atom.decoder())
  case atom.to_string(tag) {
    "error" -> decode.success(reason)
    _ -> decode.failure(reason, "error")
  }
}

@external(erlang, "filelib", "ensure_dir")
fn ensure_dir(path: Charlist) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: Charlist) -> Dynamic

@external(erlang, "file", "make_link")
fn make_hard_link(existing: Charlist, new: Charlist) -> Dynamic

@external(erlang, "file", "make_symlink")
fn make_sym_link(existing: Charlist, new: Charlist) -> Dynamic
