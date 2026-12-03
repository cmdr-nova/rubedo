//// Late recurring advancement must skip missed intervals without duplicate turns.
//// Explicit timestamps exercise exact due boundaries without a wall-clock race.

import albedo/storage/core_store
import albedo/support/store_fixture
import albedo_ext_schedule/extension as schedule
import albedo_ext_schedule/generated/sql/ledger_sql
import albedo_ext_schedule/ledger
import albedo_sdk/storage
import albedo_sdk/store
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should
import sqlight

pub fn schedules_are_session_scoped_and_advance_once_test() -> Nil {
  let assert Ok(ledger_store) =
    store_fixture.start_with_schema(
      ":memory:",
      "CREATE TABLE sessions(id TEXT PRIMARY KEY,stage TEXT NOT NULL DEFAULT 'idle',moved TEXT); INSERT INTO sessions(id) VALUES('a'),('b');",
      core_store.tables(),
    )
  let db = storage.new(ledger_store, "schedule", schedule.tables)
  let assert Ok(_) = storage.query(db, ledger_sql.initialise_schema)
  let assert Ok(first) =
    ledger.save(db, "a", None, "recurring", "inspect", 60, Some(60))
  let assert Ok(one) = ledger.save(db, "b", None, "once", "check", 60, None)
  let assert Ok([listed]) = ledger.list(db, "a", 200)
  listed |> should.equal(first)
  ledger.delete(db, "b", first.id) |> should.equal(Ok(False))
  let assert Ok([]) = ledger.due(db, first.next_at - 1)
  let assert Ok([_, _]) = ledger.due(db, first.next_at)
  storage.query(db, ledger.advance_in(_, first, first.next_at + 180))
  |> should.equal(Ok(True))
  let assert Ok(advanced) = ledger.get(db, "a", first.id)
  advanced.next_at |> should.equal(first.next_at + 240)
  storage.query(db, ledger.advance_in(_, one, one.next_at))
  |> should.equal(Ok(True))
  ledger.get(db, "b", one.id) |> should.be_error
  store.query(ledger_store, fn(connection) {
    sqlight.exec(
      "PRAGMA foreign_keys=ON; DELETE FROM sessions WHERE id='a';",
      connection,
    )
  })
  |> should.be_ok
  ledger.list(db, "a", 200) |> should.equal(Ok([]))
  assert store.close(ledger_store) == Ok(Nil)
}

/// The dispatcher leaves a job due when its session cannot be reached or its
/// inbox is full. When 25 such jobs were the oldest due, the first page of
/// 25 held only them on every tick, and a later due job never ran.
pub fn due_jobs_past_the_oldest_25_are_still_offered_test() -> Nil {
  let assert Ok(ledger_store) =
    store_fixture.start_with_schema(
      ":memory:",
      "CREATE TABLE sessions(id TEXT PRIMARY KEY,stage TEXT NOT NULL DEFAULT 'idle',moved TEXT); INSERT INTO sessions(id) VALUES('stuck'),('healthy');",
      core_store.tables(),
    )
  let db = storage.new(ledger_store, "schedule", schedule.tables)
  let assert Ok(_) = storage.query(db, ledger_sql.initialise_schema)
  let stuck =
    list.index_map(list.repeat(Nil, 26), fn(_, delay) {
      let assert Ok(job) =
        ledger.save(db, "stuck", None, "once", "unreachable", delay, None)
      job
    })
  let assert Ok(healthy) =
    ledger.save(db, "healthy", None, "once", "run me", 40, None)
  let assert Ok(due) = ledger.due(db, healthy.next_at)
  assert list.length(due) == list.length(stuck) + 1
  assert list.contains(due, healthy)
  assert store.close(ledger_store) == Ok(Nil)
}
