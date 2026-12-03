//// Files shipped in albedo's priv directory: the assets the host installed
//// (`sdk/host_resources`). The host resolves the directory once, so a
//// rebuild that deletes a checkout's priv link under a running daemon does
//// not move it. Before an install, or for a build without a priv directory,
//// `directory` answers an error and `path` resolves under a relative `priv`
//// directory instead, while `shipped` answers that there is no such file.

import albedo_file
import albedo_file/info as file_info
import albedo_sdk/host_resources
import gleam/erlang/atom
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
    Ok(dir) -> Some(albedo_file.join(dir, name))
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
  case albedo_file.read_detailed(path) {
    Ok(bytes) -> Ok(bytes)
    Error(err) ->
      Error(
        "cannot read " <> path <> ": " <> atom.to_string(file_info.reason(err)),
      )
  }
}
