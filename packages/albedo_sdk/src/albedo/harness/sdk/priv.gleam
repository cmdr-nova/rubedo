//// Files shipped in albedo's priv directory: the assets the host installed
//// (`sdk/host_resources`). The host resolves the directory once, so a
//// rebuild that deletes a checkout's priv link under a running daemon does
//// not move it. Before an install, or for a build without a priv directory,
//// `directory` answers an error and `path` resolves under a relative `priv`
//// directory instead, while `shipped` answers that there is no such file.

import albedo/harness/sdk/host_resources
import gleam/erlang/atom.{type Atom}
import gleam/option.{type Option, None, Some}
import gleam/string

/// The path of `parts` joined under the priv directory.
pub fn path(parts: List(String)) -> String {
  let root = case directory() {
    Ok(dir) -> dir
    Error(Nil) -> "priv"
  }
  string.join([root, ..parts], "/")
}

/// `name` joined under the installed priv directory. Before an install, or
/// for a build without a priv directory, there is no shipped file, rather
/// than one under a relative `priv` directory.
pub fn shipped(name: String) -> Option(String) {
  case directory() {
    Ok(dir) -> Some(join(dir, name))
    Error(Nil) -> None
  }
}

/// The installed priv directory, or an error before an install or when the
/// build has none.
pub fn directory() -> Result(String, Nil) {
  option.to_result(host_resources.assets(), Nil)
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

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Atom)

@external(erlang, "filename", "join")
fn join(directory: String, name: String) -> String
