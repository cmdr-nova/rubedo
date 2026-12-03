//// A commit never waits for the checkpointer's backfill: the backfill runs
//// on its own connection with a passive checkpoint. A defect here, such as a
//// backfill on the writer's connection or one that takes the write lock,
//// stalls every session behind a disk sync. The sync gate holds the
//// backfill inside its database fsync while the writer commits, which only
//// an in-process test can arrange on purpose.

import albedo_sqlite
import albedo_sqlite/checkpoint
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist
import gleam/erlang/process
import gleam/int
import sqlight
import sync_gate

pub fn a_commit_does_not_wait_for_a_backfill_held_in_sync_test() -> Nil {
  let gate = sync_gate.install()
  use path <- database
  let assert Ok(writer) = sqlight.open(path)
  let assert Ok(Nil) =
    sqlight.exec(
      "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA wal_autocheckpoint=0; CREATE TABLE items (data BLOB)",
      writer,
    )
  let assert Ok(worker) = checkpoint.start("file:" <> path <> "?mode=rw", path)
  sync_gate.arm(gate, sync_gate.Main)
  // Past the checkpointer's size bound, its next tick backfills, and the
  // backfill's sync of the database file is held.
  let assert Ok(Nil) =
    sqlight.exec("INSERT INTO items VALUES (zeroblob(5000000))", writer)
  assert sync_gate.entered(gate, sync_gate.Main, 10_000)
  // The writer commits, syncing only the WAL, while the backfill is held.
  let done = process.new_subject()
  process.spawn(fn() {
    process.send(done, sqlight.exec("INSERT INTO items VALUES (x'01')", writer))
  })
  let committed = process.receive(done, 5000)
  sync_gate.release(gate, sync_gate.Main)
  assert committed == Ok(Ok(Nil))
  let assert Ok(Nil) = checkpoint.close(worker)
  let _ = albedo_sqlite.close(writer)
  Nil
}

fn database(run: fn(String) -> Nil) -> Nil {
  let home =
    "/tmp/albedo-sqlite-sync-test-"
    <> charlist.to_string(os_getpid())
    <> "-"
    <> int.to_string(unique_integer([atom.create("positive")]))
  let assert True = make_dir(home) == atom.to_dynamic(atom.create("ok"))
  run(home <> "/test.db")
  let _ = del_dir_r(home)
  Nil
}

@external(erlang, "os", "getpid")
fn os_getpid() -> charlist.Charlist

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(Atom)) -> Int

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
