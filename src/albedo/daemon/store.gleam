//// One ordered writer and a fixed pool of read-only snapshot connections.

import albedo/clock
import albedo/daemon/store/checkpoint
import albedo/daemon/store/readers
import albedo/harness/protect
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import gleam/uri
import sqlight

/// Logs callbacks that hold a connection this long, with their caller.
const slow_ms = 1000

pub opaque type Store {
  Store(
    writer: Subject(Message),
    readers: Option(readers.Pool),
    captures: Option(readers.Pool),
  )
}

type FileConnections {
  FileConnections(
    readers: readers.Pool,
    captures: readers.Pool,
    checkpoint: checkpoint.Checkpoint,
  )
}

type Message {
  Run(caller: process.Pid, callback: String, run: fn(sqlight.Connection) -> Nil)
  Close(Subject(Nil))
  ReaderStopped
  CheckpointStopped
}

pub fn start(path: String, schema: String) -> Result(Store, actor.StartError) {
  actor.new_with_initialiser(60_000, fn(subject) {
    label("albedo_store", path)
    use db <- result.try(sqlight.open(path) |> result.map_error(string.inspect))
    let prepared = {
      use _ <- result.try(exec(db, schema))
      open_connections(db)
    }
    case prepared {
      Error(error) -> {
        let _ = sqlight.close(db)
        Error(error)
      }
      Ok(resources) -> {
        let pool =
          option.map(resources, fn(connections) { connections.readers })
        let selector = process.new_selector() |> process.select(subject)
        let selector = case pool {
          None -> selector
          Some(pool) ->
            process.select_specific_monitor(
              selector,
              process.monitor(readers.owner(pool)),
              fn(_) { ReaderStopped },
            )
        }
        let selector = case resources {
          None -> selector
          Some(connections) ->
            process.select_specific_monitor(
              selector,
              process.monitor(readers.owner(connections.captures)),
              fn(_) { ReaderStopped },
            )
        }
        let selector = case resources {
          None -> selector
          Some(connections) ->
            process.select_specific_monitor(
              selector,
              process.monitor(checkpoint.owner(connections.checkpoint)),
              fn(_) { CheckpointStopped },
            )
        }
        Ok(
          actor.initialised(#(db, resources))
          |> actor.selecting(selector)
          |> actor.returning(Store(
            subject,
            pool,
            option.map(resources, fn(connections) { connections.captures }),
          )),
        )
      }
    }
  })
  |> actor.on_message(fn(state, message) {
    let #(db, resources) = state
    case message {
      Run(caller, callback, run) -> {
        let began = clock.monotonic_ms()
        run(db)
        log_duration(caller, callback, began)
        collect_over(131_072)
        actor.continue(state)
      }
      ReaderStopped -> actor.stop_abnormal("storage reader stopped")
      CheckpointStopped -> actor.stop_abnormal("storage checkpoint stopped")
      Close(reply) -> {
        option.map(resources, fn(connections) {
          readers.close(connections.captures)
          readers.close(connections.readers)
          checkpoint.close(connections.checkpoint)
        })
        let _ = sqlight.close(db)
        process.send(reply, Nil)
        actor.stop()
      }
    }
  })
  |> actor.start
  |> result.map(fn(started) { started.data })
}

fn open_connections(
  db: sqlight.Connection,
) -> Result(Option(FileConnections), String) {
  use path <- result.try(one(
    db,
    "SELECT file FROM pragma_database_list WHERE name='main'",
    [],
    decode.field(0, decode.string, decode.success),
    "main database is unavailable",
  ))
  case path {
    "" -> Ok(None)
    _ -> {
      use mode <- result.try(one(
        db,
        "PRAGMA journal_mode=WAL",
        [],
        decode.field(0, decode.string, decode.success),
        "database journal mode is unavailable",
      ))
      case mode {
        "wal" -> {
          // The checkpoint worker backfills; a WAL a pinned reader let grow
          // is cut back to this size when the writer next restarts it.
          use _ <- result.try(exec(
            db,
            "PRAGMA wal_autocheckpoint=0; PRAGMA journal_size_limit=8388608",
          ))
          let uri = "file:" <> uri.percent_encode(path)
          let read_only = uri <> "?mode=ro&cache=private"
          use pool <- result.try(readers.start(read_only, 4))
          case readers.start(read_only, 1) {
            Error(error) -> {
              readers.close(pool)
              Error(error)
            }
            Ok(captures) ->
              case checkpoint.start(uri <> "?mode=rw&cache=private", path) {
                Ok(worker) -> Ok(Some(FileConnections(pool, captures, worker)))
                Error(error) -> {
                  readers.close(captures)
                  readers.close(pool)
                  Error(error)
                }
              }
          }
        }
        _ -> Error("file-backed storage requires WAL")
      }
    }
  }
}

fn log_duration(caller: process.Pid, callback: String, began: Int) -> Nil {
  let held = clock.monotonic_ms() - began
  case held >= slow_ms {
    True ->
      io.println_error(
        "store: one query held the store "
        <> int.to_string(held)
        <> " ms for "
        <> string.inspect(caller_label(caller))
        <> " in "
        <> callback,
      )
    False -> Nil
  }
}

pub fn owner(store: Store) -> process.Pid {
  let Store(subject, _, _) = store
  let assert Ok(pid) = process.subject_owner(subject)
  pid
}

pub fn close(store: Store) -> Nil {
  let Store(subject, _, _) = store
  actor.call(subject, 5000, Close)
}

/// The result of `run` in the store. A queued `run` executes even after its
/// caller stopped waiting, so a deadline would report a failure for work that
/// still happens: the caller waits as long as the store is alive.
pub fn query(store: Store, run: fn(sqlight.Connection) -> a) -> a {
  let Store(writer, _, _) = store
  call_subject(writer, fn(reply) {
    Run(process.self(), callback_name(run), fn(db) {
      process.send(reply, run(db))
    })
  })
}

/// Loans the separate capture lane until its callback returns. No actor may
/// wait for this lane: the callback can itself wait for a session actor.
/// Private in-memory stores have no loan; their actor uses the writer instead.
pub fn capture_snapshot(
  store: Store,
  run: fn(Option(sqlight.Connection)) -> a,
) -> a {
  case store.captures {
    None -> run(None)
    Some(pool) ->
      readers.run(pool, fn(db) {
        let assert Ok(_) = exec(db, "BEGIN")
        let value = run(Some(db))
        let assert Ok(_) = exec(db, "ROLLBACK")
        value
      })
  }
}

/// Runs a callback on one independent read connection in one read snapshot.
pub fn snapshot(store: Store, run: fn(sqlight.Connection) -> a) -> a {
  let Store(writer, pool, _) = store
  case pool {
    None ->
      call_subject(writer, fn(reply) {
        Run(process.self(), callback_name(run), fn(db) {
          let assert Ok(_) = exec(db, "PRAGMA query_only=ON; BEGIN")
          let value = run(db)
          let assert Ok(_) = exec(db, "ROLLBACK; PRAGMA query_only=OFF")
          process.send(reply, value)
        })
      })
    Some(pool) ->
      readers.run(pool, fn(db) {
        let assert Ok(_) = exec(db, "BEGIN")
        let value = run(db)
        let assert Ok(_) = exec(db, "ROLLBACK")
        value
      })
  }
}

fn call_subject(
  subject: Subject(message),
  make: fn(Subject(a)) -> message,
) -> a {
  let assert Ok(owner) = process.subject_owner(subject)
  let monitor = process.monitor(owner)
  let reply = process.new_subject()
  process.send(subject, make(reply))
  let answer =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
    |> process.selector_receive_forever
  process.demonitor_process(monitor)
  let assert Ok(value) = answer as "the store stopped"
  value
}

/// Runs one statement in the store for its effect.
pub fn write(
  store: Store,
  sql: String,
  arguments: List(sqlight.Value),
) -> Result(Nil, String) {
  query(store, run(_, sql, arguments))
}

/// Reads rows in the store.
pub fn read(
  store: Store,
  sql: String,
  arguments: List(sqlight.Value),
  decoder: decode.Decoder(a),
) -> Result(List(a), String) {
  case store.readers {
    None -> snapshot(store, rows(_, sql, arguments, decoder))
    Some(pool) -> readers.run(pool, rows(_, sql, arguments, decoder))
  }
}

/// Runs one or more statements that return nothing, such as a schema.
pub fn exec(db: sqlight.Connection, sql: String) -> Result(Nil, String) {
  sqlight.exec(sql, db) |> result.map_error(message)
}

/// Runs one statement for its effect, discarding any rows it returns.
pub fn run(
  db: sqlight.Connection,
  sql: String,
  arguments: List(sqlight.Value),
) -> Result(Nil, String) {
  rows(db, sql, arguments, decode.dynamic) |> result.replace(Nil)
}

/// Deletes the rows `tables` keep for `session`: the cleanup an extension
/// that owns session-keyed tables registers with a `CleanPlugin`.
pub fn forget_session(
  db: sqlight.Connection,
  tables: List(String),
  session: String,
) -> Result(Nil, String) {
  list.try_each(tables, fn(table) {
    run(db, "DELETE FROM " <> table <> " WHERE session=?", [
      sqlight.text(session),
    ])
  })
}

pub fn rows(
  db: sqlight.Connection,
  sql: String,
  arguments: List(sqlight.Value),
  decoder: decode.Decoder(a),
) -> Result(List(a), String) {
  sqlight.query(sql, db, arguments, decoder) |> result.map_error(message)
}

/// The first row, or `missing` when there is none.
pub fn one(
  db: sqlight.Connection,
  sql: String,
  arguments: List(sqlight.Value),
  decoder: decode.Decoder(a),
  missing: String,
) -> Result(a, String) {
  use found <- result.try(rows(db, sql, arguments, decoder))
  list.first(found) |> result.replace_error(missing)
}

/// Commits `body` on success and rolls it back on failure. Nested calls use
/// a savepoint; an outer transaction acquires the write lock immediately.
pub fn transaction(
  db: sqlight.Connection,
  body: fn() -> Result(a, String),
) -> Result(a, String) {
  let #(begin, commit, rollback) = case autocommit(db) {
    True -> #("BEGIN IMMEDIATE", "COMMIT", "ROLLBACK")
    False -> #(
      "SAVEPOINT albedo_transaction",
      "RELEASE albedo_transaction",
      "ROLLBACK TO albedo_transaction; RELEASE albedo_transaction",
    )
  }
  use _ <- result.try(exec(db, begin))
  case body() {
    Ok(value) ->
      case exec(db, commit) {
        Ok(_) -> Ok(value)
        Error(error) -> {
          let _ = sqlight.exec(rollback, db)
          Error(error)
        }
      }
    Error(error) -> {
      let _ = sqlight.exec(rollback, db)
      Error(error)
    }
  }
}

/// Batches schema before normal writers start. The callback uses writer queries;
/// an in-memory store must not admit snapshots until this returns.
pub fn initialise(
  store: Store,
  body: fn() -> Result(a, String),
) -> Result(a, String) {
  use _ <- result.try(query(store, exec(_, "SAVEPOINT albedo_schema")))
  case protect.guarded(body) {
    Ok(value) ->
      case query(store, exec(_, "RELEASE albedo_schema")) {
        Ok(_) -> Ok(value)
        Error(error) -> {
          let _ =
            query(store, exec(
              _,
              "ROLLBACK TO albedo_schema; RELEASE albedo_schema",
            ))
          Error(error)
        }
      }
    Error(error) -> {
      let _ =
        query(store, exec(_, "ROLLBACK TO albedo_schema; RELEASE albedo_schema"))
      Error(error)
    }
  }
}

@external(erlang, "esqlite3", "get_autocommit")
fn autocommit(db: sqlight.Connection) -> Bool

/// Adds each `#(name, type)` column the table lacks: the only migration
/// these tables need.
pub fn add_columns(
  db: sqlight.Connection,
  table: String,
  columns: List(#(String, String)),
) -> Result(Nil, String) {
  use present <- result.try(rows(
    db,
    "PRAGMA table_info(" <> table <> ")",
    [],
    decode.field(1, decode.string, decode.success),
  ))
  columns
  |> list.filter(fn(column) { !list.contains(present, column.0) })
  |> list.try_each(fn(column) {
    exec(
      db,
      "ALTER TABLE " <> table <> " ADD COLUMN " <> column.0 <> " " <> column.1,
    )
  })
}

fn message(error: sqlight.Error) -> String {
  error.message
}

@external(erlang, "albedo_inspect", "label")
fn label(kind: String, id: String) -> Nil

@external(erlang, "albedo_session", "collect_over")
fn collect_over(words: Int) -> Nil

@external(erlang, "albedo_inspect", "callback_name")
fn callback_name(callback: fn(sqlight.Connection) -> a) -> String

@external(erlang, "proc_lib", "get_label")
fn caller_label(pid: process.Pid) -> dynamic.Dynamic
