//// `autocommit` follows a connection into and out of a transaction, `close`
//// is complete when it returns, the read pool answers queued reads on
//// read-only connections, and the checkpointer, which a writer's commits
//// never wait on, leaves every committed frame in the database file when it
//// closes. Each runs against a real database in a scratch directory the test
//// removes.

import albedo_sqlite
import albedo_sqlite/checkpoint
import albedo_sqlite/readers
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist
import gleam/erlang/process
import gleam/int
import gleam/list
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

/// esqlite finalizes a statement only when the garbage collector frees it,
/// and `sqlight.close` leaves a connection with one outstanding open. The
/// heap here is large enough that the query cannot trigger a collection, so
/// its statement is still outstanding at the close. The close must still be
/// the database's last: it moves the log into the file and removes the
/// `-wal` and `-shm` files before it returns.
pub fn close_is_complete_with_a_statement_left_to_the_collector_test() -> Nil {
  use path <- database
  let min_heap_size = atom.create("min_heap_size")
  let previous = process_flag(min_heap_size, 1_000_000)
  let _ = garbage_collect()
  // Loading a module collects the loading process's garbage, so the first
  // round, which loads what it calls, may free the statement before the
  // close. The second round runs with all of it loaded.
  let _ = query_then_close(path <> ".load")
  let left = query_then_close(path)
  let _ = process_flag(min_heap_size, previous)
  assert left == []
}

/// A process that borrows a connection leaves its statements in its own heap,
/// which the owner's `close` cannot collect; `release` in the borrower
/// finalizes them, so the owner's close is complete.
pub fn a_borrower_releases_what_it_ran_before_the_owner_closes_test() -> Nil {
  use path <- database
  let _ = borrowed_then_closed(path <> ".load", True)
  assert borrowed_then_closed(path, True) == []
}

/// Opens a WAL database at `path`, lends the connection to a live process
/// that counts its rows, releasing it when `release` is set, then closes it
/// from this process and answers which of its `-wal` and `-shm` files are
/// left.
fn borrowed_then_closed(path: String, release: Bool) -> List(String) {
  let assert Ok(connection) = sqlight.open(path)
  let assert Ok(Nil) =
    sqlight.exec(
      "PRAGMA journal_mode=WAL; CREATE TABLE items (n INTEGER); INSERT INTO items VALUES (1), (2), (3)",
      connection,
    )
  let done = process.new_subject()
  let borrower =
    process.spawn_unlinked(fn() {
      // A large heap keeps the borrower from collecting on its own.
      let _ = process_flag(atom.create("min_heap_size"), 1_000_000)
      let counted = count(connection)
      case release {
        True -> albedo_sqlite.release(connection)
        False -> Nil
      }
      process.send(done, counted)
      // Stay alive: an exit would free the statements too.
      process.sleep_forever()
    })
  assert process.receive(done, 5000) == Ok(Ok(3))
  let assert Ok(Nil) = albedo_sqlite.close(connection)
  let left =
    list.filter(["-wal", "-shm"], fn(suffix) { is_file(path <> suffix) })
  process.kill(borrower)
  left
}

/// Queries a new WAL database at `path`, closes it, and answers which of its
/// `-wal` and `-shm` files are left.
fn query_then_close(path: String) -> List(String) {
  let assert Ok(connection) = sqlight.open(path)
  let assert Ok(Nil) =
    sqlight.exec(
      "PRAGMA journal_mode=WAL; CREATE TABLE items (n INTEGER); INSERT INTO items VALUES (1), (2), (3)",
      connection,
    )
  assert count(connection) == Ok(3)
  let assert Ok(Nil) = albedo_sqlite.close(connection)
  list.filter(["-wal", "-shm"], fn(suffix) { is_file(path <> suffix) })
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
  readers.close(pool)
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
  checkpoint.close(worker)
  // An immutable connection reads the database file alone, never the WAL.
  let assert Ok(file) = sqlight.open("file:" <> path <> "?immutable=1")
  assert count(file) == Ok(3)
  let _ = albedo_sqlite.close(file)
  let _ = albedo_sqlite.close(writer)
  Nil
}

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

@external(erlang, "erlang", "process_flag")
fn process_flag(flag: Atom, value: Int) -> Int

@external(erlang, "erlang", "garbage_collect")
fn garbage_collect() -> Bool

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
