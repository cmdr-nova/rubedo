//// Disposable directories and files for tests. Each directory lives under
//// `TMPDIR`, or `/tmp` when it is unset, with a random name, and the test
//// that made it removes it.

import albedo_bytes/ids
import albedo_env
import albedo_file
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/list
import gleam/option

/// A new empty directory whose name starts with `prefix`.
pub fn directory(prefix: String) -> String {
  let base = option.unwrap(albedo_env.lookup("TMPDIR"), "/tmp")
  let path = albedo_file.join(base, prefix <> ids.random_hex(16))
  assert make_dir(path) == ok()
  path
}

/// A new root holding an empty `workspace` and `home`, as
/// `#(root, workspace, home)`.
pub fn fixture() -> #(String, String, String) {
  let root = directory("albedo-skills-")
  let workspace = albedo_file.join(root, "workspace")
  let home = albedo_file.join(root, "home")
  assert make_dir(workspace) == ok()
  assert make_dir(home) == ok()
  #(root, workspace, home)
}

/// Writes `content` to `relative` under `base`, creating its parents, and
/// returns the file's path.
pub fn write(base: String, relative: String, content: String) -> String {
  let path = albedo_file.join(base, relative)
  assert ensure_dir(path) == ok()
  assert write_file(path, content) == ok()
  path
}

/// Writes `bytes` to the file at `path`, replacing what it held.
pub fn write_bytes(path: String, bytes: BitArray) -> Nil {
  assert write_binary(path, bytes) == ok()
}

/// The text of `relative` under `base`.
pub fn read(base: String, relative: String) -> String {
  let assert Ok(bytes) = albedo_file.read(albedo_file.join(base, relative))
  let assert Ok(text) = bit_array.to_string(bytes)
  text
}

/// Replaces the file at `link` under `base` with a symlink to `target`
/// under `base`.
pub fn replace_with_symlink(base: String, target: String, link: String) -> Nil {
  let link = albedo_file.join(base, link)
  assert delete(link) == ok()
  assert make_symlink(albedo_file.join(base, target), link) == ok()
}

/// Sets the permission bits of `relative` under `base`.
pub fn chmod(base: String, relative: String, mode: Int) -> Nil {
  assert change_mode(albedo_file.join(base, relative), mode) == ok()
}

/// A path under `TMPDIR` for a new SQLite database, which does not exist
/// yet.
pub fn database() -> String {
  let base = option.unwrap(albedo_env.lookup("TMPDIR"), "/tmp")
  albedo_file.join(base, "albedo-" <> ids.random_hex(16) <> ".sqlite")
}

/// Removes the database at `path`, its WAL and shared-memory files, and its
/// backup directory, whichever are there.
pub fn remove_database(path: String) -> Nil {
  list.each(["", "-wal", "-shm"], fn(suffix) {
    let _ = delete(path <> suffix)
    Nil
  })
  cleanup(path <> ".backup")
}

/// Removes `root` and everything under it, if it is still there.
pub fn cleanup(root: String) -> Nil {
  let _ = del_dir_r(root)
  Nil
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "filelib", "ensure_dir")
fn ensure_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, content: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_binary(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic

@external(erlang, "file", "make_symlink")
fn make_symlink(target: String, link: String) -> Dynamic

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
