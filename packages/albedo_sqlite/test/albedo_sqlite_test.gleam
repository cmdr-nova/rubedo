//// `autocommit` follows a connection into and out of a transaction, the read
//// pool answers queued reads on read-only connections, and the checkpointer, which a writer's commits never wait on, leaves every
//// committed frame in the database file when it closes. Each runs against
//// a real database in a scratch directory the test removes.

import albedo_sqlite
import albedo_sqlite/checkpoint
import albedo_sqlite/readers
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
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
  let assert Ok(Nil) = sqlight.close(connection)
  Nil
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
  let _ = sqlight.close(writer)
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
  let _ = sqlight.close(file)
  let _ = sqlight.close(writer)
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
  let home =
    "/tmp/albedo-sqlite-test-"
    <> int.to_string(unique_integer([atom.create("positive")]))
  let assert True = make_dir(home) == atom.to_dynamic(atom.create("ok"))
  run(home <> "/test.db")
  let _ = del_dir_r(home)
  Nil
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer(modifiers: List(Atom)) -> Int

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
