//// A replacement keeps the destination whole and private, and a failed one
//// leaves it as it was with no temporary file behind. Bounded reads count
//// bytes, including partial UTF-8 and exact end-of-file boundaries. Each runs
//// against the real file system, in a scratch directory the test removes.

import albedo_file
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/int
import gleam/list
import gleam/option.{None}
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn replacement_roundtrips_with_private_mode_test() -> Nil {
  use home <- scratch
  let path = home <> "/cache"
  assert albedo_file.read(path) == Error(Nil)
  assert albedo_file.read_optional(path) == Ok(None)
  assert albedo_file.write_private(path, <<"héllo\n":utf8>>) == Ok(Nil)
  assert albedo_file.read(path) == Ok(bit_array.from_string("héllo\n"))
  assert mode(path) == 0o600
  assert albedo_file.write_private(path, <<"replacement":utf8>>) == Ok(Nil)
  assert albedo_file.read(path) == Ok(bit_array.from_string("replacement"))
  assert mode(path) == 0o600
  assert list_dir(home) == Ok(["cache"])
}

pub fn failed_replacement_preserves_the_destination_test() -> Nil {
  use home <- scratch
  let destination = home <> "/cache"
  let assert True = make_dir(destination) == ok()
  let marker = destination <> "/existing"
  let assert True = write_file(marker, <<"preserved">>) == ok()
  let assert Error(albedo_file.WriteError(_)) =
    albedo_file.write_private(destination, <<"replacement">>)
  assert albedo_file.read(marker) == Ok(<<"preserved">>)
  assert list_dir(home) == Ok(["cache"])
}

pub fn bounded_reads_count_bytes_test() -> Nil {
  use home <- scratch
  let path = home <> "/bytes"
  assert albedo_file.write_private(path, <<"aéz":utf8>>) == Ok(Nil)
  assert albedo_file.read_prefix(path, 2) == Ok(<<97, 195>>)
  assert albedo_file.read_range(path, 1, 2) == Ok(<<195, 169>>)
  assert albedo_file.read_range(path, 3, 65_536) == Ok(<<"z">>)
  assert albedo_file.read_range(path, 4, 10) == Ok(<<>>)
  assert albedo_file.read_range(path, 100, 10) == Ok(<<>>)
  assert albedo_file.read_range(path, 0, 0) == Ok(<<>>)
  assert albedo_file.read_range(path, -1, 1) == Error(albedo_file.InvalidRange)
  assert albedo_file.read_range(path, 0, -1) == Error(albedo_file.InvalidRange)
  assert albedo_file.read_prefix(path <> "/missing", 10)
    == Error(albedo_file.Unavailable)
  assert albedo_file.read_prefix(home, 10) == Error(albedo_file.Unavailable)
}

/// Runs `run` in a fresh directory under /tmp and removes it afterwards.
fn scratch(run: fn(String) -> Nil) -> Nil {
  let home =
    "/tmp/albedo-file-test-"
    <> int.to_string(unique_integer([atom.create("positive")]))
  let assert True = make_dir(home) == ok()
  run(home)
  let _ = del_dir_r(home)
  Nil
}

/// The permission bits of `path`, field 7 of OTP's `#file_info{}` record.
fn mode(path: String) -> Int {
  let assert Ok(info) = read_file_info(path)
  let assert Ok(mode) = decode.run(info, decode.at([7], decode.int))
  int.bitwise_and(mode, 0o777)
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer(modifiers: List(Atom)) -> Int

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "file", "read_file_info")
fn read_file_info(path: String) -> Result(Dynamic, Dynamic)

/// The names in a directory.
fn list_dir(path: String) -> Result(List(String), Nil) {
  case file_list_dir(path) {
    Ok(names) -> Ok(list.map(names, charlist.to_string))
    Error(_) -> Error(Nil)
  }
}

@external(erlang, "file", "list_dir")
fn file_list_dir(path: String) -> Result(List(Charlist), Dynamic)
