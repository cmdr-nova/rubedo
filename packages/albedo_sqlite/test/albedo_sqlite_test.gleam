//// `autocommit` follows a connection into and out of a transaction, `close`
//// is complete when it returns, the read pool answers queued reads on
//// read-only connections, and the checkpointer, which a writer's commits
//// never wait on, leaves every committed frame in the database file when it
//// closes and the WAL alone while nothing commits. Each runs against a real database in a scratch directory the test
//// removes.

import albedo_property/poll
import albedo_sqlite
import albedo_sqlite/checkpoint
import albedo_sqlite/generated/sql/schema_sql
import albedo_sqlite/readers
import albedo_sqlite/schema
import albedo_sqlite/statement
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/result
import gleeunit
import sqlight

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn autocommit_ends_inside_a_transaction_test() -> Nil {
  let assert Ok(connection) = sqlight.open(":memory:")
  let assert True = albedo_sqlite.autocommit(connection)
  let assert Ok(Nil) = sqlight.exec("BEGIN", connection)
  let assert False = albedo_sqlite.autocommit(connection)
  let assert Ok(Nil) =
    sqlight.exec("SAVEPOINT inner; RELEASE inner", connection)
  let assert False = albedo_sqlite.autocommit(connection)
  let assert Ok(Nil) = sqlight.exec("COMMIT", connection)
  let assert True = albedo_sqlite.autocommit(connection)
  let assert Ok(Nil) = albedo_sqlite.close(connection)
  Nil
}

pub fn native_schema_reads_ignore_main_and_temp_pragma_collisions_test() -> Nil {
  let assert Ok(db) = sqlight.open(":memory:")
  let names = [
    "pragma_table_info", "pragma_index_list", "pragma_index_info",
    "pragma_foreign_key_list", "pragma_database_list",
  ]
  list.each(names, fn(name) {
    let assert Ok(Nil) = sqlight.exec("CREATE TABLE " <> name <> "(fake)", db)
    let assert Ok(Nil) =
      sqlight.exec("CREATE TEMP TABLE " <> name <> "(fake)", db)
  })
  let assert Ok(Nil) =
    sqlight.exec(
      "CREATE TABLE \"old \"\" name\"(Existing INTEGER PRIMARY KEY, note REFERENCES \"old \"\" name\");CREATE UNIQUE INDEX \"quoted ' index\" ON \"old \"\" name\"(lower(note));CREATE TABLE empty_indexes(value);",
      db,
    )
  let name = "old \" name"
  assert schema.column_names(db:, table_name: name) == Ok(["Existing", "note"])
  assert schema.column_names(db:, table_name: "missing") == Ok([])
  assert schema.main_database_path(db) == Ok("")
  assert schema_sql.indexes(db:, name: "empty_indexes") == Ok([])
  assert schema_sql.indexes(db:, name: "missing") == Ok([])
  assert schema_sql.index_columns(db:, name: "missing") == Ok([])
  let assert Ok([index]) = schema_sql.indexes(db:, name:)
  assert index.name == "quoted ' index"
  let assert Ok([column]) = schema_sql.index_columns(db:, name: index.name)
  assert column.name == None
  let assert Ok([key]) = schema_sql.foreign_keys(db:, name:)
  assert key.parent == name
  assert key.source == "note"
  assert key.target == None
  assert schema_sql.foreign_keys(db:, name: "missing") == Ok([])
  assert schema.add_columns(on: db, table: name, additions: [
      #("EXISTING", "SELECT never_execute_this_statement()"),
      #(
        "Backfilled",
        "ALTER TABLE \"old \"\" name\" ADD COLUMN Backfilled INTEGER",
      ),
    ])
    == Ok(["Backfilled"])
  assert schema.column_names(db:, table_name: name)
    == Ok(["Existing", "note", "Backfilled"])
  let assert Ok(Nil) =
    sqlight.exec("CREATE TEMP TABLE empty_indexes(temp_value)", db)
  assert schema.column_names(db:, table_name: "empty_indexes")
    == Ok(["temp_value"])
  let assert Ok(Nil) = albedo_sqlite.close(db)
  Nil
}

pub fn batch_add_columns_skips_generated_columns_test() -> Nil {
  let assert Ok(db) = sqlight.open(":memory:")
  let assert Ok(Nil) =
    sqlight.exec(
      "CREATE TABLE example(base INTEGER, Derived INTEGER AS (base + 1) STORED)",
      db,
    )
  assert schema.add_columns(on: db, table: "example", additions: [
      #("derived", "ALTER TABLE example ADD COLUMN derived INTEGER"),
      #("extra", "ALTER TABLE example ADD COLUMN extra INTEGER"),
    ])
    == Ok(["extra"])
  assert schema.column_names(db:, table_name: "example")
    == Ok(["base", "extra"])
  let assert Ok(Nil) = albedo_sqlite.close(db)
  Nil
}

/// Regression: esqlite's step answers `$busy` when another connection holds the
/// lock past the busy timeout, which its own fetch loop does not match, so the
/// query crashed its caller. It must answer the error `exec` answers.
pub fn a_query_that_meets_a_held_lock_is_a_busy_error_test() -> Nil {
  use path <- database
  let assert Ok(holder) = sqlight.open(path)
  let assert Ok(Nil) =
    sqlight.exec(
      "PRAGMA journal_mode=WAL; CREATE TABLE items (n INTEGER); BEGIN IMMEDIATE",
      holder,
    )
  let assert Ok(waiter) = sqlight.open(path)
  let insert = "INSERT INTO items VALUES (1)"
  let assert Ok(Nil) = sqlight.exec("PRAGMA busy_timeout=0", waiter)
  assert albedo_sqlite.rows_native(insert, waiter, [], decode.success(Nil))
    == Error(sqlight.SqlightError(sqlight.Busy, "database is locked", -1))
  assert albedo_sqlite.rows_native(insert, waiter, [], decode.success(Nil))
    |> result.replace(Nil)
    == albedo_sqlite.exec_native(insert, waiter)
  // A lock released within the busy timeout is waited for.
  let assert Ok(Nil) = sqlight.exec("PRAGMA busy_timeout=60000", waiter)
  let done = process.new_subject()
  let inserting =
    process.spawn(fn() {
      process.send(done, albedo_sqlite.run(insert, waiter, []))
    })
  assert poll.eventually(30_000, 1, fn() { in_step(inserting) })
  let assert Ok(Nil) = sqlight.exec("COMMIT", holder)
  assert process.receive(done, 60_000) == Ok(Ok(Nil))
  assert count(waiter) == Ok(1)
  let assert Ok(Nil) = albedo_sqlite.close(waiter)
  let assert Ok(Nil) = albedo_sqlite.close(holder)
  Nil
}

/// Whether `pid` is in the native call that runs a statement.
fn in_step(pid: process.Pid) -> Bool {
  let step = #(atom.create("esqlite3_nif"), atom.create("step"), 1)
  process_info(pid, CurrentFunction) == #(CurrentFunction, step)
}

type ProcessItem {
  CurrentFunction
}

@external(erlang, "erlang", "process_info")
fn process_info(
  pid: process.Pid,
  item: ProcessItem,
) -> #(ProcessItem, #(Atom, Atom, Int))

/// esqlite finalizes a prepared statement only when the garbage collector frees
/// it, and `sqlight.close` leaves a connection with one outstanding open. The VM
/// does not finalize what a collection frees during that collection: it
/// queues each finalizer on a scheduler, and a close that does not wait for
/// the queue can reach SQLite first. The process here leaves its statements to
/// the close's collection, which runs on a dirty scheduler for a heap this
/// large and queues their finalizers on scheduler 1, while the closer is bound
/// to scheduler 2. The close must still be the database's last: it moves the
/// log into the file and removes the `-wal` and `-shm` files before it
/// returns.
pub fn close_is_complete_with_statements_left_to_the_collector_test() -> Nil {
  use path <- database
  // Loading a module collects the loading process's garbage, so the first
  // round, which loads what it calls, may free the statements before the
  // close. The second round runs with all of it loaded.
  let _ =
    on_scheduler_2(large_heap, fn() { prepare_then_close(path <> ".load") })
  assert on_scheduler_2(large_heap, fn() { prepare_then_close(path) }) == []
}

/// The owner's `close` cannot collect the garbage of a process that borrowed
/// the connection, so each of the borrower's queries must have finalized its
/// statement before it returned.
pub fn a_borrower_leaves_no_statement_to_the_owners_close_test() -> Nil {
  use path <- database
  let _ =
    on_scheduler_2(small_heap, fn() { borrowed_then_closed(path <> ".load") })
  assert on_scheduler_2(small_heap, fn() { borrowed_then_closed(path) }) == []
}

/// Statements each round prepares.
const statements = 5000

/// Words of heap that hold every statement of a round without a collection,
/// past the size at which the VM collects on a dirty scheduler.
const large_heap = 4_000_000

const small_heap = 233

/// Opens a WAL database at `path`, lends the connection to a live process
/// that counts its rows many times, then closes it from this process and
/// answers which of its `-wal` and `-shm` files are left.
fn borrowed_then_closed(path: String) -> List(String) {
  let assert Ok(connection) = sqlight.open(path)
  let assert Ok(Nil) =
    sqlight.exec(
      "PRAGMA journal_mode=WAL; CREATE TABLE items (n INTEGER); INSERT INTO items VALUES (1), (2), (3)",
      connection,
    )
  let done = process.new_subject()
  let borrower =
    spawn_opt(
      fn() {
        process.send(done, count_many(connection))
        // Stay alive: an exit would free the statements too.
        process.sleep_forever()
      },
      [Scheduler(2), MinHeapSize(large_heap)],
    )
  assert process.receive(done, 60_000) == Ok(True)
  let assert Ok(Nil) = albedo_sqlite.close(connection)
  let left =
    list.filter(["-wal", "-shm"], fn(suffix) { is_file(path <> suffix) })
  process.kill(borrower)
  left
}

/// Prepares many statements on a new WAL database at `path`, closes it, and
/// answers which of its `-wal` and `-shm` files are left.
fn prepare_then_close(path: String) -> List(String) {
  let assert Ok(connection) = sqlight.open(path)
  let assert Ok(Nil) =
    sqlight.exec(
      "PRAGMA journal_mode=WAL; CREATE TABLE items (n INTEGER); INSERT INTO items VALUES (1), (2), (3)",
      connection,
    )
  assert list.repeat(Nil, statements)
    |> list.all(fn(_) {
      statement.prepare(connection, "SELECT count(*) FROM items")
      |> result.is_ok
    })
  let assert Ok(Nil) = albedo_sqlite.close(connection)
  list.filter(["-wal", "-shm"], fn(suffix) { is_file(path <> suffix) })
}

/// Whether `statements` counts of the items each found all three.
fn count_many(connection: sqlight.Connection) -> Bool {
  list.repeat(Nil, statements)
  |> list.all(fn(_) { count(connection) == Ok(3) })
}

/// `erlang:spawn_opt` options. `Scheduler` binds the process to one normal
/// scheduler, an option the VM accepts but does not document.
type SpawnOption {
  Scheduler(Int)
  MinHeapSize(Int)
}

@external(erlang, "erlang", "spawn_opt")
fn spawn_opt(run: fn() -> Nil, options: List(SpawnOption)) -> process.Pid

/// Runs `run` in a process bound to scheduler 2 with a heap of at least
/// `heap` words, and answers its result.
fn on_scheduler_2(heap: Int, run: fn() -> a) -> a {
  let result = process.new_subject()
  let _ =
    spawn_opt(fn() { process.send(result, run()) }, [
      Scheduler(2),
      MinHeapSize(heap),
    ])
  let assert Ok(value) = process.receive(result, 60_000)
  value
}

pub fn the_pool_reads_and_refuses_writes_test() -> Nil {
  use path <- database
  let assert Ok(writer) = sqlight.open(path)
  let assert Ok(Nil) =
    sqlight.exec(
      "PRAGMA journal_mode=WAL; CREATE TABLE items (n INTEGER); INSERT INTO items VALUES (1), (2), (3)",
      writer,
    )
  let assert Ok(pool) = readers.start("file:" <> path <> "?mode=ro", 2)
  let counts =
    list.map([1, 2, 3, 4, 5, 6], fn(_) {
      readers.run(pool, fn(db) { count(db) })
    })
  assert counts == list.repeat(Ok(Ok(3)), 6)
  let assert Ok(Error(_)) =
    readers.run(pool, fn(db) {
      sqlight.exec("INSERT INTO items VALUES (4)", db)
    })
  let assert Ok(Nil) = readers.close(pool)
  assert readers.run(pool, fn(db) { count(db) }) == Error(Nil)
  let _ = albedo_sqlite.close(writer)
  Nil
}

pub fn closing_backfills_every_commit_test() -> Nil {
  use path <- database
  let assert Ok(writer) = sqlight.open(path)
  let assert Ok(Nil) =
    sqlight.exec(
      "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE items (n INTEGER)",
      writer,
    )
  let assert Ok(worker) = checkpoint.start("file:" <> path <> "?mode=rw", path)
  let assert Ok(Nil) =
    sqlight.exec("INSERT INTO items VALUES (1), (2), (3)", writer)
  let assert Ok(Nil) = checkpoint.close(worker)
  // An immutable connection reads the database file alone, never the WAL.
  let assert Ok(file) = sqlight.open("file:" <> path <> "?immutable=1")
  assert count(file) == Ok(3)
  let _ = albedo_sqlite.close(file)
  let _ = albedo_sqlite.close(writer)
  Nil
}

/// Regression: every tick opened and searched the WAL file, a read a second
/// for every idle daemon. With no commit since the last backfill a tick leaves
/// the file alone, and a commit has the next tick measure it again.
pub fn an_idle_checkpointer_leaves_the_wal_alone_test() -> Nil {
  use path <- database
  let assert Ok(writer) = sqlight.open(path)
  let assert Ok(Nil) =
    sqlight.exec(
      "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE items (n INTEGER)",
      writer,
    )
  let open = #(atom.create("file"), atom.create("open"), 2)
  let wal = [dynamic.string(path <> "-wal"), atom.to_dynamic(atom.create("_"))]
  let _ = trace_pattern(open, [#(wal, [], [])], [Global])
  let _ = trace(All, True, [Call])
  let assert Ok(worker) = checkpoint.start("file:" <> path <> "?mode=rw", path)
  let opened =
    process.new_selector()
    |> process.select_record(atom.create("trace"), 3, fn(_) { Nil })
  let idle = process.selector_receive(opened, 2500)
  let assert Ok(Nil) = sqlight.exec("INSERT INTO items VALUES (1)", writer)
  let measured = process.selector_receive(opened, 2500)
  let _ = trace(All, False, [Call])
  let _ = trace_pattern(open, False, [Global])
  let assert Ok(Nil) = checkpoint.close(worker)
  let _ = albedo_sqlite.close(writer)
  assert idle == Error(Nil) as "an idle tick opened the WAL"
  assert measured == Ok(Nil) as "the tick after a commit did not read the WAL"
}

type TraceTarget {
  All
}

type TraceFlag {
  Call
  Global
}

@external(erlang, "erlang", "trace_pattern")
fn trace_pattern(
  function: #(Atom, Atom, Int),
  match: a,
  flags: List(TraceFlag),
) -> Int

/// With no `{tracer, _}` flag, the calling process receives the messages.
@external(erlang, "erlang", "trace")
fn trace(target: TraceTarget, enable: Bool, flags: List(TraceFlag)) -> Int

fn count(db: sqlight.Connection) -> Result(Int, sqlight.Error) {
  case
    sqlight.query(
      "SELECT count(*) FROM items",
      db,
      [],
      decode.field(0, decode.int, decode.success),
    )
  {
    Ok([n]) -> Ok(n)
    Ok(_) -> Ok(-1)
    Error(error) -> Error(error)
  }
}

/// Runs `run` with a database path in a fresh directory under /tmp, and
/// removes the directory afterwards.
fn database(run: fn(String) -> Nil) -> Nil {
  // The OS pid keeps directories apart across test VMs; a unique integer
  // alone restarts in each VM.
  let home =
    "/tmp/albedo-sqlite-test-"
    <> charlist.to_string(os_getpid())
    <> "-"
    <> int.to_string(unique_integer([atom.create("positive")]))
  let assert True = make_dir(home) == atom.to_dynamic(atom.create("ok"))
  run(home <> "/test.db")
  let _ = del_dir_r(home)
  Nil
}

@external(erlang, "filelib", "is_file")
fn is_file(path: String) -> Bool

@external(erlang, "os", "getpid")
fn os_getpid() -> charlist.Charlist

@external(erlang, "erlang", "unique_integer")
fn unique_integer(modifiers: List(Atom)) -> Int

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
