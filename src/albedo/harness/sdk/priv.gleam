//// Files shipped in albedo's priv directory.
////
//// The daemon pins the priv directory once at boot (`albedo_priv`), so a
//// rebuild that relinks the build tree does not move it under a running
//// daemon. Without an application priv directory, paths resolve under a
//// relative `priv` directory instead.

import albedo/harness/sdk/text
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/option.{Some}
import gleam/string

/// The path of `parts` joined under the priv directory.
pub fn path(parts: List(String)) -> String {
  let root = case text.from_characters(native_dir()) {
    Ok(Some(dir)) -> dir
    _ -> "priv"
  }
  string.join([root, ..parts], "/")
}

/// The priv directory, or an error when the application has none.
pub fn directory() -> Result(String, Nil) {
  case text.from_characters(native_dir()) {
    Ok(Some(dir)) -> Ok(dir)
    _ -> Error(Nil)
  }
}

/// The bytes of the priv file at `parts`, or `cannot read PATH: REASON`
/// naming the file error.
pub fn read(parts: List(String)) -> Result(BitArray, String) {
  let path = path(parts)
  case read_file(path) {
    Ok(bytes) -> Ok(bytes)
    Error(reason) ->
      Error("cannot read " <> path <> ": " <> atom.to_string(reason))
  }
}

@external(erlang, "albedo_priv", "dir")
fn native_dir() -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Atom)
