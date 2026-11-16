//// A group either stays unwritten or, once its record is durable, is
//// finished by the next recovery, however far its publication got. These
//// run against the real file system in scratch directories.

import albedo_file
import albedo_file/journal.{type Journal}
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/int

type Refusal {
  Empty
}

fn journal(directory: String) -> Journal(Refusal) {
  journal.Journal(
    directory:,
    record: ".recovery",
    tag: "test_group",
    limit: 4096,
    check: fn(files) {
      case dict.is_empty(files) {
        True -> Error(Empty)
        False -> Ok(Nil)
      }
    },
  )
}

pub fn a_commit_replaces_every_file_privately_test() -> Nil {
  use directory <- scratch
  let files = dict.from_list([#("a", <<"one">>), #("b", <<"two">>)])
  assert journal.commit(journal(directory), files) == Ok(Nil)
  assert read(directory, "a") == Ok(<<"one">>)
  assert read(directory, "b") == Ok(<<"two">>)
  assert mode(albedo_file.join(directory, "b")) == 0o600
  assert read(directory, ".recovery") == Error(Nil)
}

pub fn a_refused_group_writes_nothing_test() -> Nil {
  use directory <- scratch
  assert journal.commit(journal(directory), dict.new())
    == Error(journal.Refused(Empty))
  assert read(directory, ".recovery") == Error(Nil)
}

/// The record is durable before any file is replaced, so a failure part way
/// through publication leaves it, and recovery finishes the group.
pub fn recovery_finishes_a_group_interrupted_mid_publication_test() -> Nil {
  use directory <- scratch
  let assert True = make_dir(albedo_file.join(directory, "b")) == ok()
  let files = dict.from_list([#("a", <<"new a">>), #("b", <<"new b">>)])
  let assert Error(journal.Unrecovered(journal.RecoveryFailed(
    journal.WriteFile("b"),
    reason,
  ))) = journal.commit(journal(directory), files)
  assert atom.to_string(reason) == "eisdir"
  assert read(directory, "a") == Ok(<<"new a">>)
  let assert Ok(_) = read(directory, ".recovery")
  // Until the obstacle goes, every recovery reports the same step.
  let assert Error(journal.RecoveryFailed(journal.WriteFile("b"), _)) =
    journal.recover(journal(directory))
  let assert True = del_dir(albedo_file.join(directory, "b")) == ok()
  assert journal.recover(journal(directory)) == Ok(Nil)
  assert read(directory, "a") == Ok(<<"new a">>)
  assert read(directory, "b") == Ok(<<"new b">>)
  assert read(directory, ".recovery") == Error(Nil)
}

/// A process killed after writing the record, before replacing any file,
/// leaves only the record; the next commit finishes it before its own group.
pub fn the_next_commit_finishes_a_recorded_group_first_test() -> Nil {
  use directory <- scratch
  let record =
    term_to_binary(#(
      atom.create("test_group"),
      1,
      dict.from_list([#("a", <<"recorded a">>), #("b", <<"recorded b">>)]),
    ))
  let assert Ok(Nil) =
    albedo_file.write_private(albedo_file.join(directory, ".recovery"), record)
  let files = dict.from_list([#("b", <<"next b">>)])
  assert journal.commit(journal(directory), files) == Ok(Nil)
  assert read(directory, "a") == Ok(<<"recorded a">>)
  assert read(directory, "b") == Ok(<<"next b">>)
  assert read(directory, ".recovery") == Error(Nil)
}

pub fn records_that_are_not_ours_or_not_private_are_refused_test() -> Nil {
  use directory <- scratch
  let path = albedo_file.join(directory, ".recovery")
  let assert Ok(Nil) = albedo_file.write_private(path, <<"junk">>)
  assert journal.recover(journal(directory)) == Error(journal.InvalidRecord)
  let other =
    term_to_binary(#(
      atom.create("other_group"),
      1,
      dict.from_list([#("a", <<>>)]),
    ))
  let assert Ok(Nil) = albedo_file.write_private(path, other)
  assert journal.recover(journal(directory)) == Error(journal.InvalidRecord)
  let empty = term_to_binary(#(atom.create("test_group"), 1, dict.new()))
  let assert Ok(Nil) = albedo_file.write_private(path, empty)
  assert journal.recover(journal(directory))
    == Error(journal.RefusedRecord(Empty))
  let assert True = change_mode(path, 0o644) == ok()
  assert journal.recover(journal(directory)) == Error(journal.UnsafeRecord)
  let assert True = change_mode(path, 0o600) == ok()
  let assert Ok(Nil) =
    albedo_file.write_private(
      path,
      bit_array.concat([empty, <<0:size(40_000)>>]),
    )
  assert journal.recover(journal(directory)) == Error(journal.UnsafeRecord)
}

/// A record outlives the VM that wrote it, so a fresh VM may recover one
/// whose tag it has never made into an atom. The bytes are written by hand
/// so the tag is not an atom here until `recover` runs.
pub fn a_fresh_vm_recovers_a_record_whose_tag_is_not_yet_an_atom_test() -> Nil {
  use directory <- scratch
  let tag =
    "fresh_group_" <> int.to_string(unique_integer([atom.create("positive")]))
  let name = bit_array.from_string(tag)
  let record =
    bit_array.concat([
      // Version 131, a three-element tuple, then the tag as a UTF-8 atom.
      <<131, 104, 3, 119, { bit_array.byte_size(name) }>>,
      name,
      // The version 1, then a map of one file "a" holding "one".
      <<97, 1, 116, 1:size(32)>>,
      <<109, 1:size(32), "a">>,
      <<109, 3:size(32), "one">>,
    ])
  let path = albedo_file.join(directory, ".recovery")
  let assert Ok(Nil) = albedo_file.write_private(path, record)
  let fresh = journal.Journal(..journal(directory), tag:)
  assert journal.recover(fresh) == Ok(Nil)
  assert read(directory, "a") == Ok(<<"one">>)
  assert read(directory, ".recovery") == Error(Nil)
}

fn read(directory: String, name: String) -> Result(BitArray, Nil) {
  albedo_file.read(albedo_file.join(directory, name))
}

/// Runs `run` in a fresh directory under /tmp and removes it afterwards.
fn scratch(run: fn(String) -> Nil) -> Nil {
  let directory =
    "/tmp/albedo-journal-test-"
    <> int.to_string(unique_integer([atom.create("positive")]))
  let assert True = make_dir(directory) == ok()
  run(directory)
  let _ = del_dir_r(directory)
  Nil
}

fn mode(path: String) -> Int {
  let assert Ok(info) = read_file_info(path)
  int.bitwise_and(element(8, info), 0o777)
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(term: a) -> BitArray

@external(erlang, "erlang", "element")
fn element(position: Int, tuple: Dynamic) -> Int

@external(erlang, "erlang", "unique_integer")
fn unique_integer(modifiers: List(Atom)) -> Int

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir")
fn del_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

@external(erlang, "file", "read_file_info")
fn read_file_info(path: String) -> Result(Dynamic, Dynamic)
