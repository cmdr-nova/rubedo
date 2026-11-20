//// The built-in daemon cannot install arbitrary test extensions. Probe the
//// cross-extension contract here: schema-before-use, deferred data, order,
//// backup propagation, disabled-but-installed owners, and failure short-circuit.

import albedo/composition/selection
import albedo/session/inbox
import albedo/storage/core_store
import albedo_file
import albedo_sdk/extension
import albedo_sdk/migration
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/list
import gleam/result
import gleeunit/should
import sqlight

pub fn contributed_migrations_keep_their_phases_and_stop_on_failure_test() -> Nil {
  let assert Ok(ledger) = store.start(":memory:", "", core_store.tables())
  let installed = [
    extension.Extension(
      "owner",
      "",
      [],
      [
        extension.MigrationPlugin(
          extension.SchemaMigration("owner-schema", migration.Additive, fn(db) {
            store.add_columns(db, "owner", [#("revision", "INTEGER DEFAULT 1")])
          }),
        ),
        extension.MigrationPlugin(
          extension.DataMigration(
            "owner-data",
            migration.Additive,
            fn(scope, backup) {
              let ledger = storage.ledger(scope)
              use _ <- result.try(store.read(
                ledger,
                "SELECT 1 FROM core_ready",
                [],
                decode.dynamic,
              ))
              store.write(
                ledger,
                "INSERT INTO applied(name,backup) VALUES('owner',?)",
                [sqlight.text(backup)],
              )
              |> result.replace(1)
            },
          ),
        ),
      ],
      extension.storage_initialise(fn(scope) {
        let ledger = storage.ledger(scope)
        store.query(ledger, store.exec(
          _,
          "CREATE TABLE owner(id INTEGER); CREATE TABLE applied(name TEXT,backup TEXT)",
        ))
      }),
      tables: [],
      uses: [],
    ),
    extension.Extension(
      "sibling",
      "",
      [],
      [
        extension.MigrationPlugin(
          extension.DataMigration(
            "sibling-data",
            migration.Additive,
            fn(scope, backup) {
              let ledger = storage.ledger(scope)
              store.write(
                ledger,
                "INSERT INTO applied(name,backup) VALUES('sibling',?)",
                [sqlight.text(backup)],
              )
              |> result.replace(1)
            },
          ),
        ),
      ],
      extension.storage_initialise(fn(scope) {
        let ledger = storage.ledger(scope)
        // This initialiser depends on the previous owner's schema upgrade.
        store.write(ledger, "INSERT INTO owner(revision) VALUES(2)", [])
      }),
      tables: [],
      uses: [],
    ),
  ]
  // Neither extension is enabled for sessions, but both own durable tables.
  let assert Ok(#(_, [])) =
    extension.install(
      installed,
      [],
      [],
      extension.Startup(
        inbox.extension_inbox(),
        fn(_, _, _) { Nil },
        selection.capability([], []),
        extension.unscoped(ledger),
      ),
    )
  let assert Ok([2]) =
    store.read(
      ledger,
      "SELECT revision FROM owner",
      [],
      decode.field(0, decode.int, decode.success),
    )
  let assert Ok([]) =
    store.read(ledger, "SELECT * FROM applied", [], decode.dynamic)
  let assert Error(_) = extension.migrate(installed, ledger, "/backup")
  let assert Ok([]) =
    store.read(ledger, "SELECT * FROM applied", [], decode.dynamic)
  let assert Ok(_) =
    store.query(ledger, store.exec(_, "CREATE TABLE core_ready(id INTEGER)"))
  extension.migrate(installed, ledger, "/backup")
  |> should.equal(Ok([#("owner-data", 1), #("sibling-data", 1)]))
  let assert Ok(rows) =
    store.read(ledger, "SELECT name,backup FROM applied ORDER BY rowid", [], {
      use name <- decode.field(0, decode.string)
      use backup <- decode.field(1, decode.string)
      decode.success(#(name, backup))
    })
  rows |> should.equal([#("owner", "/backup"), #("sibling", "/backup")])
  store.close(ledger)
}

/// A breaking migration commits its record before it writes, so a run that
/// fails half way still leaves the home refused by a build without it. An
/// additive one records nothing.
pub fn breaking_migrations_are_recorded_before_they_write_test() -> Nil {
  let path = temporary_database()
  let assert Ok(ledger) = store.start(path, "", core_store.tables())
  let installed = [
    extension.Extension(
      "owner",
      "",
      [],
      [
        extension.MigrationPlugin(
          extension.SchemaMigration("owner-added", migration.Additive, fn(db) {
            store.exec(db, "CREATE TABLE added(id INTEGER)")
          }),
        ),
        extension.MigrationPlugin(
          extension.SchemaMigration(
            "owner-rewritten",
            migration.Breaking,
            fn(db) { store.exec(db, "CREATE TABLE rewritten(id INTEGER)") },
          ),
        ),
        extension.MigrationPlugin(
          extension.DataMigration("owner-moved", migration.Breaking, fn(_, _) {
            Error("interrupted")
          }),
        ),
      ],
      extension.storage_initialise(fn(_) { Ok(Nil) }),
      tables: [],
      uses: [],
    ),
  ]
  let assert Ok(#(_, [])) =
    extension.install(
      installed,
      [],
      [],
      extension.Startup(
        inbox.extension_inbox(),
        fn(_, _, _) { Nil },
        selection.capability([], []),
        extension.unscoped(ledger),
      ),
    )
  let assert Error(_) = extension.migrate(installed, ledger, "/backup")
  store.close(ledger)
  migration.unknown(path, extension.migration_names(installed))
  |> should.equal(Ok([]))
  migration.unknown(path, ["owner-added"])
  |> should.equal(Ok(["owner-moved", "owner-rewritten"]))
  cleanup(path)
}

/// Reading a new home's record creates no database there.
pub fn a_new_home_records_nothing_and_stays_unwritten_test() -> Nil {
  let path = temporary_database()
  migration.unknown(path, []) |> should.equal(Ok([]))
  albedo_file.is_regular(path) |> should.be_false
}

/// A daemon that stopped or crashed may leave commits in the write-ahead log
/// alone. The check sees a record there, and leaves the database and both
/// sidecars byte for byte as it found them: a read-write connection would
/// checkpoint the log into the database and delete it on close.
pub fn the_check_reads_a_crashed_homes_log_without_writing_test() -> Nil {
  let live = temporary_database()
  let assert Ok(writer) = sqlight.open(live)
  let assert Ok(_) =
    sqlight.exec(
      "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE breaking_migrations(name TEXT PRIMARY KEY,recorded_at INTEGER NOT NULL); INSERT INTO breaking_migrations VALUES('from_the_future',0);",
      writer,
    )
  // The files as a daemon killed now leaves them, the record only in the log.
  let crashed = temporary_database()
  let unindexed = temporary_database()
  let unreadable = temporary_database()
  list.each(["", "-wal", "-shm"], fn(suffix) {
    let assert Ok(_) = copy(live <> suffix, crashed <> suffix)
    let assert Ok(_) = copy(live <> suffix, unindexed <> suffix)
    let assert Ok(_) = copy(live <> suffix, unreadable <> suffix)
  })
  let _ = albedo_sqlite.close(writer)
  cleanup(live)
  let before = files(crashed)
  migration.unknown(crashed, []) |> should.equal(Ok(["from_the_future"]))
  files(crashed) |> should.equal(before)
  // A build that knows the record then opens the home to write, in the same
  // process: the check's read-only handles must not linger in its way.
  let assert Ok(ledger) = store.start(crashed, "", core_store.tables())
  let assert Ok(_) =
    store.query(ledger, store.exec(_, "CREATE TABLE after_check(id INTEGER)"))
  let assert Ok(_) =
    store.query(ledger, store.exec(_, "PRAGMA wal_checkpoint(TRUNCATE)"))
  store.close(ledger)
  cleanup(crashed)

  // Without its index the log cannot be read unwritten: the check fails
  // rather than miss the record, and creates nothing.
  albedo_file.delete(unindexed <> "-shm")
  let before = files(unindexed)
  let assert Error(_) = migration.unknown(unindexed, [])
  files(unindexed) |> should.equal(before)
  cleanup(unindexed)

  // A log that is there but cannot be read may hold the only copy of the
  // record, so it is not taken for an absent one.
  let assert True = change_mode(unreadable <> "-wal", 0o000) == ok()
  let assert Error(_) = migration.unknown(unreadable, [])
  let assert True = change_mode(unreadable <> "-wal", 0o600) == ok()
  cleanup(unreadable)
}

/// Another program's last connection closes by checkpointing, deleting the
/// `-shm` index and then the log. A check that looks in between sees a log of
/// commits with no index. It waits for the close to finish and reads the
/// record, rather than refusing the home as if a crash had left it so.
pub fn a_check_that_meets_a_closing_log_waits_for_it_test() -> Nil {
  let live = temporary_database()
  let assert Ok(writer) = sqlight.open(live)
  let assert Ok(_) =
    sqlight.exec(
      "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE breaking_migrations(name TEXT PRIMARY KEY,recorded_at INTEGER NOT NULL); INSERT INTO breaking_migrations VALUES('from_the_future',0); PRAGMA wal_checkpoint(TRUNCATE); CREATE TABLE later(id INTEGER);",
      writer,
    )
  // The files mid-close: everything checkpointed, the index already gone,
  // the log not yet.
  let closing = temporary_database()
  list.each(["", "-wal"], fn(suffix) {
    let assert Ok(_) = copy(live <> suffix, closing <> suffix)
  })
  let _ = albedo_sqlite.close(writer)
  cleanup(live)
  let finish_close = fn() { albedo_file.delete(closing <> "-wal") }
  migration.read_waiting(closing, 3, finish_close)
  |> should.equal(Ok(["from_the_future"]))
  cleanup(closing)
}

/// A copy that fails leaves nothing under the backup's name, nor its
/// partial, and records nothing: the home is copied again next time.
pub fn a_failed_backup_leaves_nothing_test() -> Nil {
  let path = temporary_database()
  let assert Ok(db) = sqlight.open(path)
  let assert Ok(_) = migration.record(db, "already_run")
  let assert Ok(_) = albedo_sqlite.close(db)
  let backup = path <> ".backups/albedo-before-breaking-1.sqlite"
  albedo_file.ensure_parent(backup)
  // VACUUM INTO refuses a destination that is not empty.
  let assert Ok(_) = write(backup <> migration.partial_suffix, <<"in the way">>)
  let assert Error(_) = migration.back_up(path, ["pending"], backup)
  albedo_file.is_regular(backup) |> should.be_false
  albedo_file.is_regular(backup <> migration.partial_suffix) |> should.be_false
  migration.unknown(path, []) |> should.equal(Ok(["already_run"]))

  // A copy that succeeds is private, and records the pending names.
  let assert Ok(_) = migration.back_up(path, ["pending"], backup)
  albedo_file.is_regular(backup) |> should.be_true
  mode(backup) |> should.equal(0o600)
  mode(path <> ".backups") |> should.equal(0o700)
  migration.unknown(path, []) |> should.equal(Ok(["already_run", "pending"]))
  cleanup(path)
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

/// The permission bits of `path`.
fn mode(path: String) -> Int {
  let assert Ok(info) = read_file_info(path)
  let assert Ok(mode) = decode.run(info, decode.at([7], decode.int))
  int.bitwise_and(mode, 0o777)
}

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

fn write(path: String, bytes: BitArray) -> Result(Nil, Nil) {
  case write_file(path, bytes) == ok() {
    True -> Ok(Nil)
    False -> Error(Nil)
  }
}

@external(erlang, "file", "read_file_info")
fn read_file_info(path: String) -> Result(Dynamic, Dynamic)

/// A cleanly stopped home has no log. Reading it creates none, nor an index.
pub fn the_check_leaves_a_stopped_home_without_sidecars_test() -> Nil {
  let path = temporary_database()
  let assert Ok(writer) = sqlight.open(path)
  let assert Ok(_) =
    sqlight.exec(
      "PRAGMA journal_mode=WAL; CREATE TABLE breaking_migrations(name TEXT PRIMARY KEY,recorded_at INTEGER NOT NULL); INSERT INTO breaking_migrations VALUES('from_the_future',0);",
      writer,
    )
  let assert Ok(_) = albedo_sqlite.close(writer)
  let before = files(path)
  before
  |> list.map(fn(entry) { entry.1 })
  |> should.equal([True, False, False])
  migration.unknown(path, ["from_the_future"]) |> should.equal(Ok([]))
  files(path) |> should.equal(before)
  cleanup(path)
}

/// The database and its sidecars: whether each exists, and its bytes.
fn files(path: String) -> List(#(String, Bool, BitArray)) {
  list.map(["", "-wal", "-shm"], fn(suffix) {
    case albedo_file.read(path <> suffix) {
      Ok(bytes) -> #(suffix, True, bytes)
      Error(Nil) -> #(suffix, False, <<>>)
    }
  })
}

@external(erlang, "file", "copy")
fn copy(from: String, to: String) -> Result(Int, Dynamic)

@external(erlang, "albedo_runtime_test_support", "temporary_database")
fn temporary_database() -> String

@external(erlang, "albedo_runtime_test_support", "cleanup")
fn cleanup(path: String) -> Nil
