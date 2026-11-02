//// Snapshot isolation and connection-owner death need gates inside store callbacks.
//// HTTP tests cannot stop an individual connection owner or interleave snapshot reads,
//// nor read at the moment a store closes.

import albedo/daemon/store
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/result
import gleam/uri
import gleeunit/should
import sqlight

@external(erlang, "albedo_runtime_test_support", "temporary_database")
fn temporary_database() -> String

@external(erlang, "albedo_runtime_test_support", "cleanup")
fn cleanup(path: String) -> Nil

const schema =
  "CREATE TABLE samples(value INTEGER); INSERT INTO samples VALUES(1);"

fn count(connection: sqlight.Connection) -> Result(Int, String) {
  store.one(
    connection,
    "SELECT COUNT(*) FROM samples",
    [],
    decode.field(0, decode.int, decode.success),
    "count missing",
  )
}

pub fn a_query_on_a_stopped_store_fails_at_once_test() -> Nil {
  let assert Ok(db) = store.start(":memory:", "")
  store.close(db)
  let caller =
    process.spawn_unlinked(fn() {
      store.query(db, fn(_) { Nil })
      Nil
    })
  let monitor = process.monitor(caller)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(30_000)
    as "the caller is still waiting on a stopped store"
  Nil
}

pub fn memory_snapshot_is_read_only_and_serialized_test() -> Nil {
  let assert Ok(database) = store.start(":memory:", schema)
  let assert Error(_) =
    store.snapshot(database, fn(connection) {
      store.exec(connection, "INSERT INTO samples VALUES(2)")
    })
  store.snapshot(database, count) |> should.equal(Ok(1))
  store.write(database, "INSERT INTO samples VALUES(2)", [])
  |> should.equal(Ok(Nil))
  store.snapshot(database, count) |> should.equal(Ok(2))
  store.close(database)
}

pub fn file_snapshot_keeps_one_read_transaction_test() -> Nil {
  let path = temporary_database()
  let assert Ok(database) = store.start(path, schema)
  let entered = process.new_subject()
  let release_ready = process.new_subject()
  let finished = process.new_subject()
  let result = process.new_subject()
  process.spawn_unlinked(fn() {
    let value =
      store.snapshot(database, fn(connection) {
        let assert Ok(before) = count(connection)
        process.send(entered, Nil)
        let gate = process.new_subject()
        process.send(release_ready, gate)
        let assert Ok(Nil) = process.receive(gate, 30_000)
        let assert Ok(after) = count(connection)
        #(before, after)
      })
    process.send(result, value)
    process.send(finished, Nil)
  })
  let assert Ok(Nil) = process.receive(entered, 30_000)
  let writer_done = process.new_subject()
  process.spawn_unlinked(fn() {
    let result = store.write(database, "INSERT INTO samples VALUES(2)", [])
    process.send(writer_done, result)
  })
  let assert Ok(Ok(Nil)) = process.receive(writer_done, 30_000)
  let assert Ok(gate) = process.receive(release_ready, 30_000)
  process.send(gate, Nil)
  let assert Ok(#(1, 1)) = process.receive(result, 30_000)
  let assert Ok(Nil) = process.receive(finished, 30_000)
  store.close(database)
  cleanup(path)
}

pub fn stopped_file_store_ends_snapshot_waiter_test() -> Nil {
  let path = temporary_database()
  let assert Ok(database) = store.start(path, "")
  store.close(database)
  let caller =
    process.spawn_unlinked(fn() {
      store.snapshot(database, fn(_) { Nil })
      Nil
    })
  let monitor = process.monitor(caller)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(30_000)
    as "the snapshot caller is still waiting"
  cleanup(path)
}

pub fn a_closing_store_stops_its_users_before_reads_fail_test() -> Nil {
  let path = temporary_database()
  let assert Ok(database) = store.start(path, schema)
  let read = fn() {
    store.read(database, "SELECT value FROM samples", [], {
      use value <- decode.field(0, decode.int)
      decode.success(value)
    })
  }
  let seen = process.new_subject()
  // A user stopping mid-read: its read runs in its own process.
  store.stop_before_close(database, fn() {
    let done = process.new_subject()
    process.spawn_unlinked(fn() { process.send(done, read()) })
    let assert Ok(answer) = process.receive(done, 5000)
    process.send(seen, answer)
  })
  store.close(database)
  process.receive(seen, 0) |> should.equal(Ok(Ok([1])))
  read() |> should.be_error
  store.write(database, "INSERT INTO samples VALUES(2)", []) |> should.be_error
  cleanup(path)
}

pub fn connection_owner_death_stops_the_whole_store_test() -> Nil {
  list.each([True, False], fn(reader_stops) {
    let path = temporary_database()
    let assert Ok(database) = store.start(path, schema)
    let writer = store.owner(database)
    process.unlink(writer)
    let readers =
      list.map(list.repeat(Nil, 4), fn(_) {
        store.snapshot(database, fn(_) { process.self() })
      })
    let monitors = list.map([writer, ..readers], process.monitor)
    process.spawn_unlinked(fn() {
      case reader_stops {
        True ->
          store.snapshot(database, fn(_) { process.send_exit(process.self()) })
        False ->
          store.query(database, fn(_) { process.send_exit(process.self()) })
      }
    })
    list.each(monitors, fn(monitor) {
      let assert Ok(_) =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(down) { down })
        |> process.selector_receive(30_000)
        as "connection owner survived store failure"
    })
    cleanup(path)
  })
}

pub fn file_uri_uses_the_same_database_for_readers_test() -> Nil {
  let path = temporary_database() <> " ?#"
  let assert Ok(database) =
    store.start("file:" <> uri.percent_encode(path), schema)
  store.snapshot(database, count) |> should.equal(Ok(1))
  let assert Error(_) =
    store.snapshot(database, fn(db) {
      store.exec(db, "PRAGMA query_only=OFF; INSERT INTO samples VALUES(2)")
    })
  store.snapshot(database, count) |> should.equal(Ok(1))
  let assert Error(_) =
    store.read(
      database,
      "INSERT INTO samples VALUES(2) RETURNING value",
      [],
      decode.dynamic,
    )
  store.read(
    database,
    "SELECT COUNT(*) FROM samples",
    [],
    decode.field(0, decode.int, decode.success),
  )
  |> should.equal(Ok([1]))
  store.close(database)
  cleanup(path)
}

/// A schema batch spans writer calls; HTTP cannot install synthetic failing DDL.
pub fn schema_batch_rolls_back_a_failed_owner_and_nested_transaction_test() -> Nil {
  let assert Ok(database) = store.start(":memory:", schema)
  let assert Ok(_) =
    store.initialise(database, fn() {
      use _ <- result.try(
        store.query(database, fn(db) {
          store.transaction(db, fn() {
            store.exec(db, "INSERT INTO samples VALUES(2)")
          })
        }),
      )
      let assert Error(_) =
        store.initialise(database, fn() {
          use _ <- result.try(
            store.query(database, store.exec(_, "INSERT INTO samples VALUES(3)")),
          )
          Error("owner failed")
        })
      Ok(Nil)
    })
  store.query(database, count) |> should.equal(Ok(2))
  let assert Error(_) =
    store.initialise(database, fn() {
      use _ <- result.try(
        store.query(database, store.exec(_, "INSERT INTO samples VALUES(4)")),
      )
      Error("batch failed")
    })
  store.query(database, count) |> should.equal(Ok(2))
  store.close(database)
}
