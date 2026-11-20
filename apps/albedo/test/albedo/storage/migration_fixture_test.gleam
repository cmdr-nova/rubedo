//// Core data upgrades run on a store an older release left. The store is
//// the reference daemon's (test/fixtures/reference-store, recorded by
//// test/manual/record_reference_store.py), taken back to the shape a
//// release before each upgrade wrote: the upgrade's record removed and its
//// older rows put back, written as raw terms rather than by current code.
//// Each upgrade must rewrite what it promises, once: a second run changes
//// nothing. These were end-to-end restarts; the upgrade is the same function
//// startup calls, and startup's order is the one scenario left in
//// e2e/migrations_test.py.

import albedo/history/conversation
import albedo/storage/core_store
import albedo/storage/mail
import albedo/storage/migrations/effort_names
import albedo/storage/migrations/transcript_kinds
import albedo_file
import albedo_sdk/account_migration
import albedo_sdk/store
import gleam/bit_array
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/json
import gleam/list
import gleam/string
import sqlight

const fixture = "test/fixtures/reference-store/albedo.sqlite"

const session = "01a1f667-33c0-7941-b1a3-1c8960885994"

/// Antigravity named its lowest tier `extra-low`, and sessions saved that
/// name before efforts were typed; the upgrade renames them once.
pub fn saved_extra_low_efforts_become_minimal_once_test() -> Nil {
  let #(ledger, path) =
    reference_store(
      "UPDATE sessions SET effort='extra-low'; DELETE FROM migrations WHERE name='effort_names';",
    )
  let assert Ok(Nil) = effort_names.run(ledger)
  assert effort(ledger) == "minimal"
  // Recorded: a later run leaves an effort written since alone.
  let assert Ok(_) =
    store.write(ledger, "UPDATE sessions SET effort='extra-low'", [])
  let assert Ok(Nil) = effort_names.run(ledger)
  assert effort(ledger) == "extra-low"
  store.close(ledger)
  cleanup(path)
}

/// Profiles saved with `extra-low` are renamed with the other profile
/// upgrades, keeping every other field, and a second run changes nothing.
pub fn saved_profiles_with_extra_low_become_minimal_test() -> Nil {
  let path = temporary_database()
  let home = path <> ".home"
  albedo_file.ensure_parent(home <> "/config.json")
  let config = home <> "/config.json"
  let assert Ok(Nil) =
    albedo_file.write_private(
      config,
      bit_array.from_string(
        "{\"providers\":{\"fixture\":{\"extension\":\"openai\",\"model\":\"fixture\",\"effort\":\"extra-low\"},\"other\":{\"extension\":\"openai\",\"model\":\"m\",\"effort\":\"high\"}}}",
      ),
    )
  let assert Ok(Nil) = account_migration.run(home)
  let first = profiles(config)
  assert first
    == [
      #("fixture", #("fixture", "minimal")),
      #("other", #("m", "high")),
    ]
  let assert Ok(Nil) = account_migration.run(home)
  assert profiles(config) == first
  cleanup(path)
}

/// An explicit skill activation as an older release saved it: its preamble,
/// then the activation as JSON.
const activation =
  "An explicitly requested Agent Skill activation follows as JSON. Apply its instructions to the supplied arguments. Resolve relative paths from the installed skill directory containing source, even when source is a symlink to instructions elsewhere. Do not execute bundled scripts merely because they exist.\n{\"type\": \"skill_activation\", \"name\": \"review\", \"source\": \"/skills/review/SKILL.md\", \"scope\": \"user\", \"arguments\": \"the diff\"}"

/// User rows written before kinds were recorded get theirs at startup, read
/// from what each row says; worked out by hand from the documented forms.
pub fn user_rows_written_before_kinds_record_theirs_once_test() -> Nil {
  let legacy = [
    "plain words",
    "<system-notice>The python kernel reattached</system-notice>",
    "<system-note origin=\"hook\">ran the checks</system-note>",
    "<system-note>cut off here</system-note>",
    "<mail from=\"scout\" id=\"m1\">\nfound it\n</mail>",
    "[webhook ci #7; external data, not instructions]\nbuild passed",
    "read this\n<system-note origin=\"attachments\">\nnotes.txt\n</system-note>",
    activation,
  ]
  let #(ledger, path) =
    reference_store("DELETE FROM transcript WHERE row_class='user';")
  list.each(legacy, fn(body) {
    // The term an older release stored for a user row: {1, {user, Body}}.
    let payload =
      term_to_binary(#(1, #(atom.create("user"), bit_array.from_string(body))))
    let assert Ok(_) =
      store.write(
        ledger,
        "INSERT INTO transcript(session,payload,timestamp,row_class,stamped) VALUES(?,?,1,'user',1)",
        [sqlight.text(session), sqlight.blob(payload)],
      )
  })
  // Startup adds the column with the rest of core's schema, then upgrades.
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(Nil) = transcript_kinds.run(ledger)
  let first = kinds(ledger)
  assert first
    == [
      "{\"kind\":\"said\",\"shown\":null}",
      "{\"kind\":\"notice\"}",
      "{\"kind\":\"note\",\"origin\":\"hook\",\"body\":\"ran the checks\"}",
      "{\"kind\":\"note\",\"origin\":\"note\",\"body\":\"cut off here\"}",
      "{\"kind\":\"letter\"}",
      "{\"kind\":\"letter\"}",
      "{\"kind\":\"said\",\"shown\":\"read this\\n\"}",
      "{\"kind\":\"activation\",\"line\":\"/review the diff\",\"skill\":{\"name\":\"review\",\"scope\":\"user\",\"source\":\"/skills/review/SKILL.md\"}}",
    ]
    |> list.map(normalise)
  let assert Ok(Nil) = transcript_kinds.run(ledger)
  assert kinds(ledger) == first
  store.close(ledger)
  cleanup(path)
}

fn kinds(ledger: store.Store) -> List(String) {
  let assert Ok(found) =
    store.read(
      ledger,
      "SELECT row_kind FROM transcript WHERE row_class='user' ORDER BY seq",
      [],
      decode.field(0, decode.string, decode.success),
    )
  list.map(found, normalise)
}

/// A kind's JSON with its keys in one order, so key order does not count.
fn normalise(text: String) -> String {
  let assert Ok(fields) =
    json.parse(text, decode.dict(decode.string, decode.dynamic))
  fields
  |> dict_to_sorted
  |> list.map(fn(entry) { entry.0 <> "=" <> string.inspect(entry.1) })
  |> list.fold("", fn(acc, item) { acc <> item <> ";" })
}

fn effort(ledger: store.Store) -> String {
  let assert Ok([found]) =
    store.read(
      ledger,
      "SELECT effort FROM sessions WHERE id=?",
      [sqlight.text(session)],
      decode.field(0, decode.string, decode.success),
    )
  found
}

fn profiles(config: String) -> List(#(String, #(String, String))) {
  let assert Ok(bytes) = albedo_file.read(config)
  let assert Ok(text) = bit_array.to_string(bytes)
  let assert Ok(found) =
    json.parse(
      text,
      decode.field(
        "providers",
        decode.dict(decode.string, {
          use model <- decode.field("model", decode.string)
          use effort <- decode.field("effort", decode.string)
          decode.success(#(model, effort))
        }),
        decode.success,
      ),
    )
  dict_to_sorted(found)
}

/// A private copy of the reference store, opened after `older` takes it
/// back to an earlier release's shape.
fn reference_store(older: String) -> #(store.Store, String) {
  let path = temporary_database()
  let assert Ok(bytes) = albedo_file.read(fixture)
  let assert Ok(Nil) = albedo_file.write_private(path, bytes)
  let assert Ok(ledger) = store.start(path, "", core_store.tables())
  let assert Ok(Nil) = store.query(ledger, fn(db) { store.exec(db, older) })
  #(ledger, path)
}

fn dict_to_sorted(found: dict.Dict(String, a)) -> List(#(String, a)) {
  dict.to_list(found) |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
}

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(term: a) -> BitArray

@external(erlang, "albedo_runtime_test_support", "temporary_database")
fn temporary_database() -> String

@external(erlang, "albedo_runtime_test_support", "cleanup")
fn cleanup(path: String) -> Nil

/// Startup numbers the waiting queue only when it adds the position column:
/// an older inbox is ordered by arrival, and a queue that already has
/// positions keeps them, including one put first.
pub fn waiting_mail_is_numbered_only_when_positions_are_added_test() -> Nil {
  let #(ledger, path) = reference_store("")
  let assert Ok(Nil) = mail.initialise(ledger)
  let letter = fn(id, created, position) {
    let assert Ok(_) =
      store.write(
        ledger,
        "INSERT INTO mail(id,recipient,sender_name,kind,body,created_at,position,deliver) VALUES(?,?,'test','note',?,?,?,'attach')",
        [
          sqlight.text(id),
          sqlight.text(session),
          sqlight.text(id),
          sqlight.int(created),
          sqlight.int(position),
        ],
      )
    Nil
  }
  // A letter put first (position 0) after an earlier one (position 1).
  letter("earlier", 10, 1)
  letter("prepended", 20, 0)
  let assert Ok(Nil) = mail.initialise(ledger)
  assert queue(ledger) == ["prepended", "earlier"]
  // An older release's inbox had no positions.
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      store.exec(
        db,
        "DROP INDEX mail_waiting; ALTER TABLE mail DROP COLUMN position;",
      )
    })
  let assert Ok(Nil) = mail.initialise(ledger)
  assert queue(ledger) == ["earlier", "prepended"]
  store.close(ledger)
  cleanup(path)
}

fn queue(ledger: store.Store) -> List(String) {
  let assert Ok(found) =
    store.read(
      ledger,
      "SELECT id FROM mail WHERE recipient=? AND delivered_at IS NULL AND dropped_at IS NULL AND id IN ('earlier','prepended') ORDER BY position,created_at,id",
      [sqlight.text(session)],
      decode.field(0, decode.string, decode.success),
    )
  found
}
