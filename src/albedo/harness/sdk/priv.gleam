//// Files shipped in albedo's priv directory.
////
//// A checkout's build tree links albedo's priv to the source priv, and a
//// rebuild by another toolchain deletes that link under a running daemon
//// until it relinks it. The daemon pins the link's target once at boot with
//// `pin`, and every read here answers that target from then on. Without an
//// application priv directory, paths resolve under a relative `priv`
//// directory instead.

import albedo/harness/sdk/pinned
import albedo/harness/sdk/text
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/option.{Some}
import gleam/string

/// The path of `parts` joined under the priv directory.
pub fn path(parts: List(String)) -> String {
  let root = case directory() {
    Ok(dir) -> dir
    Error(Nil) -> "priv"
  }
  string.join([root, ..parts], "/")
}

/// The priv directory, or an error when the application has none. Once
/// `pin` ran, the directory it pinned.
pub fn directory() -> Result(String, Nil) {
  case pinned.get(pins(), "directory") {
    Ok(dir) -> Ok(dir)
    Error(Nil) -> application_directory()
  }
}

/// Pins the priv directory, with a priv link resolved to its target, for
/// the rest of the VM's life. The daemon calls it once at boot.
pub fn pin() -> Nil {
  case application_directory() {
    Error(Nil) -> Nil
    Ok(priv) -> {
      let resolved = case read_link(priv) {
        Ok(target) ->
          case text.from_characters(absname(target, dirname(priv))) {
            Ok(Some(resolved)) -> resolved
            _ -> priv
          }
        Error(_) -> priv
      }
      pinned.put(pins(), "directory", resolved)
    }
  }
}

fn application_directory() -> Result(String, Nil) {
  case text.from_characters(code_priv_dir(atom.create("albedo"))) {
    Ok(Some(dir)) -> Ok(dir)
    _ -> Error(Nil)
  }
}

fn pins() -> pinned.Pinned(String) {
  pinned.new("albedo/harness/sdk/priv")
}

@external(erlang, "code", "priv_dir")
fn code_priv_dir(application: Atom) -> Dynamic

@external(erlang, "file", "read_link")
fn read_link(path: String) -> Result(Dynamic, Dynamic)

@external(erlang, "filename", "absname")
fn absname(path: Dynamic, directory: String) -> Dynamic

@external(erlang, "filename", "dirname")
fn dirname(path: String) -> String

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
