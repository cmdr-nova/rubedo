//// An unset variable and an empty one are different answers, a symbolic
//// link reports itself rather than its target, and a file's revision follows
//// its size and modification time. Each runs against the real VM and file
//// system, in a scratch directory the test removes.

import albedo_env
import albedo_env/file_revision
import albedo_env/file_status
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/option.{None, Some}
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn unset_and_empty_variables_differ_test() -> Nil {
  let name = "ALBEDO_ENV_TEST_VARIABLE"
  let _ = unsetenv(charlist.from_string(name))
  let assert None = albedo_env.lookup(name)
  assert albedo_env.get(name) == ""
  let _ = putenv(charlist.from_string(name), charlist.from_string(""))
  let assert Some("") = albedo_env.lookup(name)
  let _ = putenv(charlist.from_string(name), charlist.from_string("é"))
  let assert Some("é") = albedo_env.lookup(name)
  let _ = unsetenv(charlist.from_string(name))
  Nil
}

pub fn a_link_reports_itself_and_a_revision_follows_the_file_test() -> Nil {
  let directory = scratch()
  let file = file_status.join(directory, "secret")
  let link = file_status.join(directory, "link")
  let assert Error(file_status.Missing) = file_status.link_status(file)
  let assert True = ok(write_file(file, <<"four">>))
  let assert True = ok(make_symlink(file, link))
  let assert Ok(file_status.Status(kind: file_status.Regular, size: 4, ..)) =
    file_status.link_status(file)
  let assert Ok(file_status.Status(kind: file_status.Symlink, ..)) =
    file_status.link_status(link)
  let assert Ok(Nil) = file_revision.set_modified(file, 1_700_000_000)
  let assert Ok(file_revision.Regular(file_revision.Revision(4, 1_700_000_000))) =
    file_revision.read(link)
  let assert Ok(file_revision.NotRegular) = file_revision.read(directory)
  let assert Error(Nil) =
    file_revision.read(file_status.join(directory, "missing"))
  let _ = del_dir_r(directory)
  Nil
}

fn scratch() -> String {
  let directory =
    file_status.join(
      tmp(),
      "albedo-env-test-" <> charlist.to_string(os_getpid()),
    )
  let _ = del_dir_r(directory)
  let assert True = ok(make_dir(directory))
  directory
}

/// Whether a `file` call answered `ok`.
fn ok(answer: Dynamic) -> Bool {
  answer == atom.to_dynamic(atom.create("ok"))
}

fn tmp() -> String {
  case albedo_env.lookup("TMPDIR") {
    Some(directory) if directory != "" -> directory
    _ -> "/tmp"
  }
}

@external(erlang, "os", "putenv")
fn putenv(name: Charlist, value: Charlist) -> Bool

@external(erlang, "os", "unsetenv")
fn unsetenv(name: Charlist) -> Bool

@external(erlang, "os", "getpid")
fn os_getpid() -> Charlist

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "make_symlink")
fn make_symlink(target: String, link: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
