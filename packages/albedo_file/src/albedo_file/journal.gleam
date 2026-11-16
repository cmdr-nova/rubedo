//// Durable replacement of several files in one directory as a group,
//// through a recovery record.
////
//// `commit` writes one record holding every replacement's bytes, makes the
//// record and its name durable, and then replaces each file. Before the
//// record is durable the files are unchanged. After it, the group is
//// committed: a failure or crash part way through leaves the record, and
//// the next `recover` or `commit` replaces every file from it and removes
//// it. Recovery never depends on a temporary file surviving a rename.
////
//// The record is the external term `{Tag, 1, Files}`, with `Files` a map
//// from file name to bytes. The caller serializes `commit` and `recover` on
//// a directory, for example with `albedo_file.with_lock`; this module takes
//// no lock.

import albedo_file
import albedo_file/info
import albedo_protect
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/int
import gleam/list
import gleam/result
import gleam/string

/// A directory's group replacements and their recovery record.
pub type Journal(refusal) {
  Journal(
    /// The directory holding the files and the record.
    directory: String,
    /// The record's file name within `directory`.
    record: String,
    /// The atom that tags the record term.
    tag: String,
    /// The largest record `recover` reads, in bytes.
    limit: Int,
    /// Checks a group's files, by name, before it is recorded and again
    /// before a record is replayed.
    check: fn(Dict(String, BitArray)) -> Result(Nil, refusal),
  )
}

/// A file system step, named for the error that reports it.
pub type Step {
  WriteRecord
  ReadRecord
  WriteFile(name: String)
  DeleteRecord
  OpenDirectory
  SyncDirectory
}

/// Why a committed group could not be finished. None of these holds the
/// record's bytes.
pub type RecoveryError(refusal) {
  /// The record is not a regular file of at most `limit` bytes that only its
  /// owner may read and write, or it could not be inspected.
  UnsafeRecord
  /// The record is not a term this journal writes.
  InvalidRecord
  /// `check` refused the recorded files.
  RefusedRecord(refusal)
  /// A step failed with OTP's reason, such as `eacces`, or `unknown`.
  RecoveryFailed(step: Step, reason: Atom)
}

/// Why `commit` did not commit, or did not finish, its group.
pub type CommitError(refusal) {
  /// `check` refused the group; nothing was written.
  Refused(refusal)
  /// A group already recorded could not be finished: an earlier one, before
  /// anything of this group was written, or this one, which the next
  /// `recover` finishes.
  Unrecovered(RecoveryError(refusal))
  /// Writing the record or syncing the directory failed, with OTP's reason
  /// or `unknown`. A record left behind is this group, which the next
  /// `recover` finishes.
  Failed(step: Step, reason: Atom)
}

/// Finish a group left by an interrupted `commit`, then remove its record.
/// A directory without a record has nothing to do.
pub fn recover(
  journal: Journal(refusal),
) -> Result(Nil, RecoveryError(refusal)) {
  let path = albedo_file.join(journal.directory, journal.record)
  case info.read_link(path) {
    Error(info.Missing) -> Ok(Nil)
    Error(info.Unreadable(_)) -> Error(UnsafeRecord)
    Ok(found) ->
      case
        found.kind == info.Regular
        && found.size <= journal.limit
        && int.bitwise_and(found.mode, 0o077) == 0
      {
        False -> Error(UnsafeRecord)
        True -> replay(journal, path)
      }
  }
}

fn replay(
  journal: Journal(refusal),
  path: String,
) -> Result(Nil, RecoveryError(refusal)) {
  use bytes <- result.try(
    read_file(path)
    |> result.map_error(fn(reason) {
      RecoveryFailed(ReadRecord, atom_reason(reason))
    }),
  )
  use files <- result.try(decode_record(journal, bytes))
  use _ <- result.try(journal.check(files) |> result.map_error(RefusedRecord))
  use _ <- result.try(publish(journal, files))
  use _ <- result.try(
    posix(delete(path))
    |> result.map_error(RecoveryFailed(DeleteRecord, _)),
  )
  sync_directory(journal.directory)
  |> result.map_error(fn(failure) { RecoveryFailed(failure.0, failure.1) })
}

/// The record's files. A record that is not the term `commit` writes is
/// refused.
fn decode_record(
  journal: Journal(refusal),
  bytes: BitArray,
) -> Result(Dict(String, BitArray), RecoveryError(refusal)) {
  // A safe decode refuses atoms this VM has not made, and a fresh VM
  // recovering an earlier one's record has not made the tag yet.
  let expected = atom.create(journal.tag)
  use term <- result.try(
    albedo_protect.attempt(fn() { binary_to_term(bytes, [Safe]) })
    |> result.replace_error(InvalidRecord),
  )
  let decoder = {
    use tag <- decode.field(0, atom.decoder())
    use version <- decode.field(1, decode.int)
    use files <- decode.field(2, decode.dict(decode.string, decode.bit_array))
    case tag == expected && version == 1 {
      True -> decode.success(files)
      False -> decode.failure(files, "journal record")
    }
  }
  decode.run(term, decoder) |> result.replace_error(InvalidRecord)
}

/// Replace each file in name order, then sync the directory.
fn publish(
  journal: Journal(refusal),
  files: Dict(String, BitArray),
) -> Result(Nil, RecoveryError(refusal)) {
  use _ <- result.try(
    dict.to_list(files)
    |> list.sort(fn(first, second) { string.compare(first.0, second.0) })
    |> list.try_each(fn(file) {
      let #(name, bytes) = file
      albedo_file.write_private(
        albedo_file.join(journal.directory, name),
        bytes,
      )
      |> result.map_error(fn(error) {
        RecoveryFailed(WriteFile(name), error.reason)
      })
    }),
  )
  sync_directory(journal.directory)
  |> result.map_error(fn(failure) { RecoveryFailed(failure.0, failure.1) })
}

/// Durably replace `files`, by name within the directory, as one group.
/// An earlier group's record is finished first. Each file is written with
/// mode 0600.
pub fn commit(
  journal: Journal(refusal),
  files: Dict(String, BitArray),
) -> Result(Nil, CommitError(refusal)) {
  use _ <- result.try(journal.check(files) |> result.map_error(Refused))
  use _ <- result.try(recover(journal) |> result.map_error(Unrecovered))
  use _ <- result.try(
    albedo_file.write_private(
      albedo_file.join(journal.directory, journal.record),
      term_to_binary(#(atom.create(journal.tag), 1, files)),
    )
    |> result.map_error(fn(error) { Failed(WriteRecord, error.reason) }),
  )
  use _ <- result.try(
    sync_directory(journal.directory)
    |> result.map_error(fn(failure) { Failed(failure.0, failure.1) }),
  )
  recover(journal) |> result.map_error(Unrecovered)
}

fn sync_directory(directory: String) -> Result(Nil, #(Step, Atom)) {
  use device <- result.try(
    open(directory, [Read, Raw, Directory])
    |> result.map_error(fn(reason) { #(OpenDirectory, atom_reason(reason)) }),
  )
  let synced = posix(sync(device))
  let _ = close(device)
  synced |> result.map_error(fn(reason) { #(SyncDirectory, reason) })
}

/// `ok` as `Ok(Nil)`, and `{error, Reason}` as its reason.
fn posix(outcome: Dynamic) -> Result(Nil, Atom) {
  case outcome == atom.to_dynamic(atom.create("ok")) {
    True -> Ok(Nil)
    False ->
      Error(
        decode.run(outcome, decode.at([1], decode.dynamic))
        |> result.unwrap(outcome)
        |> atom_reason,
      )
  }
}

/// A reason that is not an atom, which these raw file calls do not give,
/// reads as `unknown`.
fn atom_reason(reason: Dynamic) -> Atom {
  decode.run(reason, atom.decoder())
  |> result.unwrap(atom.create("unknown"))
}

type TermOption {
  Safe
}

/// `file:open` modes, which these constructors spell as Erlang atoms.
type Mode {
  Read
  Raw
  Directory
}

type Device

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(term: #(Atom, Int, Dict(String, BitArray))) -> BitArray

@external(erlang, "erlang", "binary_to_term")
fn binary_to_term(bytes: BitArray, options: List(TermOption)) -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic

@external(erlang, "file", "open")
fn open(path: String, modes: List(Mode)) -> Result(Device, Dynamic)

@external(erlang, "file", "sync")
fn sync(device: Device) -> Dynamic

@external(erlang, "file", "close")
fn close(device: Device) -> Dynamic
