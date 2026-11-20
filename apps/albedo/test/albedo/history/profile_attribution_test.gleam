//// Transcript rows belong to the profile that wrote them, not to its name
//// (robot-docs/settings.md, "Profile renames"). A row keeps the name it was
//// written under, and the session's rename notes say which profile owns it
//// now, or that its profile is gone.

import albedo/history/conversation
import albedo/history/history
import albedo/runtime
import albedo/session/registry
import albedo/session/session_history
import albedo/storage/migrations/session_profiles
import albedo_model as types
import albedo_sdk/session_info
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import sqlight

@external(erlang, "albedo_runtime_test_support", "temporary_database")
fn temporary_database() -> String

@external(erlang, "albedo_runtime_test_support", "cleanup")
fn cleanup(path: String) -> Nil

fn with_ledger(body: fn(store.Store) -> Nil) -> Nil {
  let path = temporary_database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = registry.initialise_core(ledger)
  // The daemon's startup migration keeps the profiles each session's rows
  // came from.
  let assert Ok(_) = session_profiles.run(ledger)
  body(ledger)
  runtime.stop(host)
  cleanup(path)
}

fn create(ledger: store.Store, id: String, profile: String) -> Nil {
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        id,
        "new session",
        "/tmp",
        profile,
        "model",
        types.Responses,
        session_info.Idle,
        None,
        None,
        False,
        None,
      ),
    )
  Nil
}

/// One row in `session` written by the profile then named `profile`.
fn write(ledger: store.Store, session: String, profile: String) -> Nil {
  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      session,
      [types.User("row")],
      session_info.Idle,
      Some(profile),
    )
  Nil
}

/// The profile each of `session`'s rows belongs to now, oldest first.
fn owners(ledger: store.Store, session: String) -> List(String) {
  let assert Ok(renames) = conversation.profile_renames(ledger, session)
  let assert Ok(rows) =
    store.read(
      ledger,
      "SELECT seq,provider FROM transcript WHERE session=? ORDER BY seq",
      [sqlight.text(session)],
      {
        use seq <- decode.field(0, decode.int)
        use provider <- decode.field(1, decode.string)
        decode.success(#(seq, provider))
      },
    )
  list.map(rows, fn(row) { conversation.renamed(renames, row.1, row.0) })
}

/// The tags a fork copies are the owners at the fork, read without notes.
fn forked(
  ledger: store.Store,
  session: String,
  branch: String,
) -> List(String) {
  let assert Ok([last]) =
    store.read(
      ledger,
      "SELECT MAX(seq) FROM transcript WHERE session=?",
      [sqlight.text(session)],
      decode.field(0, decode.int, decode.success),
    )
  let assert Ok(_) = history.fork(ledger, [], session, branch, last)
  owners(ledger, branch)
}

const gone = conversation.retired

/// Profile B is deleted by hand or by an older build, leaving its rows
/// tagged B, and A is renamed to B. B's rows stay off A.
pub fn a_deleted_profiles_rows_stay_off_a_profile_renamed_to_its_name_test() -> Nil {
  use ledger <- with_ledger
  create(ledger, "old", "B")
  write(ledger, "old", "B")
  create(ledger, "kept", "A")
  write(ledger, "kept", "A")
  let assert Ok(_) = conversation.rename_provider(ledger, "A", "B")
  write(ledger, "kept", "B")
  write(ledger, "old", "B")
  assert owners(ledger, "old") == [gone, "B"]
  assert owners(ledger, "kept") == ["B", "B"]
  assert forked(ledger, "old", "old-fork") == [gone, "B"]
}

/// A deleted profile's rows stay off a new profile that takes its name.
pub fn a_deleted_profiles_rows_stay_off_a_profile_created_with_its_name_test() -> Nil {
  use ledger <- with_ledger
  create(ledger, "session", "B")
  write(ledger, "session", "B")
  let assert Ok(_) = conversation.retire_provider(ledger, "B")
  write(ledger, "session", "B")
  assert owners(ledger, "session") == [gone, "B"]
}

/// Rows a rename gave to a profile go with it when it is deleted, and the
/// next profile to take either name gets none of them.
pub fn a_renamed_then_deleted_profile_leaves_its_rows_to_no_one_test() -> Nil {
  use ledger <- with_ledger
  create(ledger, "session", "A")
  write(ledger, "session", "A")
  let assert Ok(_) = conversation.rename_provider(ledger, "A", "B")
  write(ledger, "session", "B")
  let assert Ok(_) = conversation.retire_provider(ledger, "B")
  let assert Ok(_) = conversation.rename_provider(ledger, "C", "A")
  assert owners(ledger, "session") == [gone, gone]
}

/// A loaded session follows the same changes in memory as storage notes.
pub fn a_loaded_session_reads_rows_as_storage_does_test() -> Nil {
  let rename = [#("A", "B")]
  assert list.map(["A", "B", "C"], session_history.row_profile(rename, _))
    == ["B", gone, "C"]
  let delete = [#("B", gone)]
  assert list.map(["A", "B"], session_history.row_profile(delete, _))
    == ["A", gone]
}
