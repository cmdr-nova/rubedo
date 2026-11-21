//// One ordered writer and a fixed pool of read-only snapshot connections.
////
//// A store also carries the typed operations over core's tables that its
//// host started it with (`sdk/core_tables`), so every handle on it reaches
//// them.

import albedo_clock
import albedo_process
import albedo_process/actor_call
import albedo_protect
import albedo_sdk/core_tables
import albedo_sqlite
import albedo_sqlite/checkpoint
import albedo_sqlite/readers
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
    tables: core_tables.Tables,
  )
}

type FileConnections {
  FileConnections(
    readers: readers.Pool,
    captures: readers.Pool,
    checkpoint: checkpoint.Checkpoint,
  )
}

/// `run` does its work and answers what delivers its result; the writer
/// delivers only after the work is committed. An `alone` run manages its own
/// transaction state across messages and is never grouped.
type Message {
  Run(
    caller: process.Pid,
    callback: String,
    alone: Bool,
    run: fn(sqlight.Connection) -> fn() -> Nil,
  )
  Close(Subject(Nil))
  StopBeforeClose(reply: Subject(Nil), stop: fn() -> Nil)
  ReaderStopped
  CheckpointStopped
}

type State {
  State(
    db: sqlight.Connection,
    resources: Option(FileConnections),
    subject: Subject(Message),
    users: List(fn() -> Nil),
  )
}

/// What `read` and `write` answer once the store has closed or stopped.
const closed = "the store stopped"

/// Opens the store at `path`, runs `schema` on it, and keeps `tables`, the
/// operations over core's tables its handles reach through `tables`.
pub fn start(
  path: String,
  schema: String,
  tables: core_tables.Tables,
) -> Result(Store, actor.StartError) {
  actor.new_with_initialiser(60_000, fn(subject) {
    albedo_process.label("albedo_store", path)
    use db <- result.try(sqlight.open(path) |> result.map_error(string.inspect))
    hold_connection(db)
    let prepared = {
      use _ <- result.try(exec(db, schema))
      open_connections(db)
    }
    case prepared {
      Error(error) -> {
        let _ = albedo_sqlite.close(db)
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
          actor.initialised(State(db, resources, subject, []))
          |> actor.selecting(selector)
          |> actor.returning(Store(
            subject,
            pool,
            option.map(resources, fn(connections) { connections.captures }),
            tables,
          )),
        )
      }
    }
  })
  |> actor.on_message(handle_message)
  |> actor.start
  |> result.map(fn(started) { started.data })
}

fn handle_message(
  state: State,
  message: Message,
) -> actor.Next(State, Message) {
  let State(db, resources, subject, users) = state
  case message {
    Run(..) as first ->
      case group(db, subject, first) {
        None -> actor.continue(state)
        Some(leftover) -> handle_message(state, leftover)
      }
    StopBeforeClose(reply, stop) -> {
      let updated = State(db, resources, subject, [stop, ..users])
      process.send(reply, Nil)
      actor.continue(updated)
    }
    ReaderStopped -> actor.stop_abnormal("storage reader stopped")
    CheckpointStopped -> actor.stop_abnormal("storage checkpoint stopped")
    Close(reply) -> close_connections(db, resources, users, reply)
  }
}

/// Most runs in a batch: enough that a burst shares a commit, few enough
/// that the first caller is not kept waiting behind a long queue.
const batch_runs = 64

/// Stops the store's users, latest first, then closes its connections.
fn close_connections(
  db: sqlight.Connection,
  resources: Option(FileConnections),
  users: List(fn() -> Nil),
  reply: Subject(Nil),
) -> actor.Next(State, Message) {
  list.each(users, fn(stop) {
    let _ = albedo_protect.guarded(fn() { Ok(stop()) })
    Nil
  })
  option.map(resources, fn(connections) {
    readers.close(connections.captures)
    readers.close(connections.readers)
    checkpoint.close(connections.checkpoint)
  })
  let _ = albedo_sqlite.close(db)
  process.send(reply, Nil)
  actor.stop()
}

/// Runs `first` and every run already queued behind it in one transaction,
/// then delivers their results: a burst of writes pays for one commit, and
/// nothing is acknowledged before that commit. A lone run, or one that must
/// manage its own transaction, runs as it is. Returns the first message met
/// while gathering that could not join the batch, for the caller to handle
/// in mailbox order after the batch.
fn group(
  db: sqlight.Connection,
  subject: Subject(Message),
  first: Message,
) -> Option(Message) {
  let queued = case first, albedo_sqlite.autocommit(db) {
    Run(alone: False, ..), True -> gather(subject, [], batch_runs - 1)
    _, _ -> #([], None)
  }
  case queued {
    #([], leftover) -> {
      deliver([run_one(db, first)])
      leftover
    }
    #(rest, leftover) -> {
      let batch = [first, ..rest]
      let delivered = case exec(db, "BEGIN IMMEDIATE") {
        Error(_) -> list.map(batch, run_one(db, _))
        Ok(_) -> {
          let results =
            list.map(batch, fn(run) {
              let assert Ok(_) = exec(db, "SAVEPOINT albedo_group")
              let result = run_one(db, run)
              let assert Ok(_) = exec(db, "RELEASE albedo_group")
              result
            })
          let committing = albedo_clock.monotonic_ms()
          let committed = exec(db, "COMMIT")
          log_commit(list.length(batch), committing)
          case committed {
            Ok(_) -> results
            // Nothing was acknowledged: each run again on its own, so each
            // caller hears its own outcome.
            Error(_) -> {
              let _ = exec(db, "ROLLBACK")
              list.map(batch, run_one(db, _))
            }
          }
        }
      }
      deliver(delivered)
      leftover
    }
  }
}

/// Takes runs already in the mailbox, without waiting, up to `room`; stops
/// at the first message that cannot join the batch, and hands that back.
fn gather(
  subject: Subject(Message),
  taken: List(Message),
  room: Int,
) -> #(List(Message), Option(Message)) {
  case room {
    0 -> #(list.reverse(taken), None)
    _ ->
      case process.receive(subject, 0) {
        Error(Nil) -> #(list.reverse(taken), None)
        Ok(Run(alone: False, ..) as run) ->
          gather(subject, [run, ..taken], room - 1)
        Ok(other) -> #(list.reverse(taken), Some(other))
      }
  }
}

fn run_one(db: sqlight.Connection, message: Message) -> fn() -> Nil {
  case message {
    Run(caller, callback, _, run) -> {
      let began = albedo_clock.monotonic_ms()
      let _ = take_committed()
      let delivery = run(db)
      let committed = take_committed()
      log_duration(caller, callback, began)
      albedo_process.collect_over(131_072)
      fn() {
        delivery()
        list.each(committed, fn(callback) { callback() })
      }
    }
    _ -> fn() { Nil }
  }
}

fn deliver(deliveries: List(fn() -> Nil)) -> Nil {
  list.each(deliveries, fn(delivery) { delivery() })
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
          use pool <- result.try(
            readers.start(read_only, 4) |> result.map_error(string.inspect),
          )
          case readers.start(read_only, 1) |> result.map_error(string.inspect) {
            Error(error) -> {
              readers.close(pool)
              Error(error)
            }
            Ok(captures) ->
              case
                checkpoint.start(uri <> "?mode=rw&cache=private", path)
                |> result.map_error(string.inspect)
              {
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

/// A group's commit syncs the WAL for every run in it; a slow disk shows here
/// rather than in any one callback.
fn log_commit(runs: Int, began: Int) -> Nil {
  let held = albedo_clock.monotonic_ms() - began
  case held >= slow_ms {
    True ->
      io.println_error(
        "store: committing "
        <> int.to_string(runs)
        <> " grouped runs took "
        <> int.to_string(held)
        <> " ms",
      )
    False -> Nil
  }
}

fn log_duration(caller: process.Pid, callback: String, began: Int) -> Nil {
  let held = albedo_clock.monotonic_ms() - began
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

/// The operations over core's tables the host started this store with.
pub fn tables(store: Store) -> core_tables.Tables {
  store.tables
}

pub fn owner(store: Store) -> process.Pid {
  let Store(subject, ..) = store
  let assert Ok(pid) = process.subject_owner(subject)
  pid
}

/// Stops the store's users, then closes its read pools, its checkpointer and
/// its writer, and returns once every connection is closed. A file database
/// with no other connection is then whole: its last close moved the log into
/// it and removed the `-wal` and `-shm` files.
pub fn close(store: Store) -> Nil {
  let Store(subject, ..) = store
  actor.call(subject, 5000, Close)
}

/// Runs `stop` when the store closes, before its connections close, so a
/// process that reads the store on its own schedule is gone first. `stop` runs
/// in the store's process: it must not use the store, and every `stop` shares
/// the close's five seconds. Returns `Ok(Nil)` only once the writer has stored
/// the callback; it returns an error when the store closes or stops before
/// storing it, and when the caller is the writer itself, which could not wait
/// for its own answer. Callbacks run newest first when the store closes.
pub fn stop_before_close(
  store: Store,
  stop: fn() -> Nil,
) -> Result(Nil, String) {
  let Store(subject, ..) = store
  let caller = process.self()
  case process.subject_owner(subject) {
    Ok(owner) if owner == caller ->
      Error("the store writer cannot register its own stop callback")
    _ ->
      case
        actor_call.await_reply(subject, fn(reply) {
          StopBeforeClose(reply, stop)
        })
      {
        Ok(Nil) -> Ok(Nil)
        Error(_) -> Error(closed)
      }
  }
}

/// The result of `run` in the store. A queued `run` executes even after its
/// caller stopped waiting, so a deadline would report a failure for work that
/// still happens: the caller waits as long as the store is alive.
pub fn query(store: Store, run: fn(sqlight.Connection) -> a) -> a {
  submit(store, False, run)
}

/// Queues `run` on the writer and returns at once. `delivered` gets the result
/// in the writer's process after the commit, or never if the store stops
/// first: for an actor that must not wait for a commit before its next message.
/// `run` may call `query` on this store, which then runs inline in its batch.
pub fn query_then(
  store: Store,
  run: fn(sqlight.Connection) -> a,
  delivered: fn(a) -> Nil,
) -> Nil {
  let Store(writer, ..) = store
  process.send(writer, run_message(False, run, delivered))
}

/// What `subject` receives from a run the actor `owner` queued with
/// `query_then`, waiting as long as both it and the store live; `Error(Nil)`
/// once either stops.
pub fn await_delivery(
  store: Store,
  subject: Subject(a),
  owner: process.Pid,
) -> Result(a, Nil) {
  let Store(writer, ..) = store
  let assert Ok(writer) = process.subject_owner(writer)
  let watching = [process.monitor(owner), process.monitor(writer)]
  let answer =
    list.fold(
      watching,
      process.new_selector() |> process.select_map(subject, Ok),
      fn(selector, monitor) {
        process.select_specific_monitor(selector, monitor, fn(_) { Error(Nil) })
      },
    )
    |> process.selector_receive_forever
  list.each(watching, process.demonitor_process)
  answer
}

/// Queues `run` on the writer as a run of its own, outside any batch, and
/// returns at once. A test holds the writer with a `run` that blocks, then
/// lets it through one batch at a time.
@internal
pub fn queue_alone(store: Store, run: fn(sqlight.Connection) -> Nil) -> Nil {
  let Store(writer, ..) = store
  process.send(writer, run_message(True, run, fn(_) { Nil }))
}

/// `query` for a run that opens or closes a transaction it leaves to a later
/// run, which a shared batch transaction would break.
fn query_alone(store: Store, run: fn(sqlight.Connection) -> a) -> a {
  submit(store, True, run)
}

fn submit(store: Store, alone: Bool, run: fn(sqlight.Connection) -> a) -> a {
  let assert Ok(value) = try_submit(store, alone, run) as closed
  value
}

/// `submit`, or `Error(Nil)` when the store closed before answering.
fn try_submit(
  store: Store,
  alone: Bool,
  run: fn(sqlight.Connection) -> a,
) -> Result(a, Nil) {
  let Store(writer, ..) = store
  // A run already on this store's writer (one `query_then` queued) runs
  // inline, inside the batch it belongs to.
  case process.subject_owner(writer) == Ok(process.self()), held_connection() {
    True, Ok(db) -> Ok(run(db))
    _, _ ->
      call_subject(writer, fn(reply) {
        run_message(alone, run, process.send(reply, _))
      })
  }
}

fn run_message(
  alone: Bool,
  run: fn(sqlight.Connection) -> a,
  delivered: fn(a) -> Nil,
) -> Message {
  Run(process.self(), albedo_process.callback_name(run), alone, fn(db) {
    let value = run(db)
    fn() { delivered(value) }
  })
}

/// Loans the separate capture lane until its callback returns. No actor may
/// wait for this lane: the callback can itself wait for a session actor.
/// A process other than the caller that runs queries on the lent connection
/// calls `albedo_sqlite.release` before the loan ends, so the lane's close
/// stays complete.
/// Private in-memory stores have no loan; their actor uses the writer instead.
pub fn capture_snapshot(
  store: Store,
  run: fn(Option(sqlight.Connection)) -> a,
) -> a {
  case store.captures {
    None -> run(None)
    Some(pool) -> in_snapshot(pool, fn(db) { run(Some(db)) })
  }
}

/// Runs a callback on one independent read connection in one read snapshot.
pub fn snapshot(store: Store, run: fn(sqlight.Connection) -> a) -> a {
  let Store(readers: pool, ..) = store
  case pool {
    None -> query_alone(store, read_only(_, run))
    Some(pool) -> in_snapshot(pool, run)
  }
}

/// `run` in one read-only transaction on a private in-memory store's writer.
fn read_only(db: sqlight.Connection, run: fn(sqlight.Connection) -> a) -> a {
  let assert Ok(_) = exec(db, "PRAGMA query_only=ON; BEGIN")
  let value = run(db)
  let assert Ok(_) = exec(db, "ROLLBACK; PRAGMA query_only=OFF")
  value
}

/// `run` in one read transaction on a connection from `pool`; panics once the
/// store has closed, since `run` chooses the result type.
fn in_snapshot(pool: readers.Pool, run: fn(sqlight.Connection) -> a) -> a {
  let assert Ok(value) =
    readers.run(pool, fn(db) {
      let assert Ok(_) = exec(db, "BEGIN")
      let value = run(db)
      let assert Ok(_) = exec(db, "ROLLBACK")
      value
    })
    as closed
  value
}

fn call_subject(
  subject: Subject(message),
  make: fn(Subject(a)) -> message,
) -> Result(a, Nil) {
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
  answer
}

/// Runs one statement in the store for its effect; an error once the store
/// has closed.
pub fn write(
  store: Store,
  sql: String,
  arguments: List(sqlight.Value),
) -> Result(Nil, String) {
  writing(store, run(_, sql, arguments))
}

/// `write` for a typed operation that takes the connection: `run` on the
/// writer, and an error once the store has closed.
pub fn writing(
  store: Store,
  run: fn(sqlight.Connection) -> Result(a, String),
) -> Result(a, String) {
  try_submit(store, False, run)
  |> result.replace_error(closed)
  |> result.flatten
}

/// Whether a store error says a table does not exist. sqlight reports it under
/// SQLite's generic error code, so the message is the only place it shows.
pub fn missing_table(reason: String) -> Bool {
  string.contains(reason, "no such table")
}

/// Reads rows in the store; an error once the store has closed.
pub fn read(
  store: Store,
  sql: String,
  arguments: List(sqlight.Value),
  decoder: decode.Decoder(a),
) -> Result(List(a), String) {
  reading(store, rows(_, sql, arguments, decoder))
}

/// `read` for reads that run more than one statement, or a typed operation
/// that takes the connection: `run` on a reader, outside a snapshot, and an
/// error once the store has closed.
pub fn reading(
  store: Store,
  run: fn(sqlight.Connection) -> Result(a, String),
) -> Result(a, String) {
  case store.readers {
    None -> try_submit(store, True, read_only(_, run))
    Some(pool) -> readers.run(pool, run)
  }
  |> result.replace_error(closed)
  |> result.flatten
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

/// Runs `callback` on the writer once the write `db` belongs to commits, right
/// after that write's caller has its answer; a rolled-back transaction drops
/// it. Call it inside a `query` or `query_then` run. `callback` must only send.
pub fn after_commit(_db: sqlight.Connection, callback: fn() -> Nil) -> Nil {
  register_committed(callback)
}

/// Commits `body` on success and rolls it back on failure. Nested calls use
/// a savepoint; an outer transaction acquires the write lock immediately.
pub fn transaction(
  db: sqlight.Connection,
  body: fn() -> Result(a, String),
) -> Result(a, String) {
  transaction_with(db, fn(error) { error }, body)
}

/// `transaction` for a body that fails with the caller's own error type:
/// any error of `body` rolls it back and is answered as it is, and `failed`
/// turns a failure to begin or commit into that type.
pub fn transaction_with(
  db: sqlight.Connection,
  failed: fn(String) -> e,
  body: fn() -> Result(a, e),
) -> Result(a, e) {
  let #(begin, commit, rollback) = case albedo_sqlite.autocommit(db) {
    True -> #("BEGIN IMMEDIATE", "COMMIT", "ROLLBACK")
    False -> #(
      "SAVEPOINT albedo_transaction",
      "RELEASE albedo_transaction",
      "ROLLBACK TO albedo_transaction; RELEASE albedo_transaction",
    )
  }
  use _ <- result.try(exec(db, begin) |> result.map_error(failed))
  // A rolled-back body committed nothing, so nobody hears of it.
  let registered = committed_mark()
  case body() {
    Ok(value) ->
      case exec(db, commit) {
        Ok(_) -> Ok(value)
        Error(error) -> {
          let _ = sqlight.exec(rollback, db)
          committed_restore(registered)
          Error(failed(error))
        }
      }
    Error(error) -> {
      let _ = sqlight.exec(rollback, db)
      committed_restore(registered)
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
  use _ <- result.try(query_alone(store, exec(_, "SAVEPOINT albedo_schema")))
  case albedo_protect.guarded(body) {
    Ok(value) ->
      case query_alone(store, exec(_, "RELEASE albedo_schema")) {
        Ok(_) -> Ok(value)
        Error(error) -> {
          let _ =
            query_alone(store, exec(
              _,
              "ROLLBACK TO albedo_schema; RELEASE albedo_schema",
            ))
          Error(error)
        }
      }
    Error(error) -> {
      let _ =
        query_alone(store, exec(
          _,
          "ROLLBACK TO albedo_schema; RELEASE albedo_schema",
        ))
      Error(error)
    }
  }
}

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

/// The owner process's dictionary keys: the writer connection it keeps for
/// reentrant runs, and the callbacks a run asks for once its write commits.
type Held {
  AlbedoStoreConnection
  AlbedoStoreCommitted
}

/// A process dictionary entry. `Undefined` is the atom `get` answers for an
/// absent key.
type Slot(a) {
  Undefined
  Slot(a)
}

fn hold_connection(db: sqlight.Connection) -> Nil {
  dictionary_put(AlbedoStoreConnection, Slot(db))
  Nil
}

fn held_connection() -> Result(sqlight.Connection, Nil) {
  case dictionary_get(AlbedoStoreConnection) {
    Slot(db) -> Ok(db)
    Undefined -> Error(Nil)
  }
}

fn register_committed(callback: fn() -> Nil) -> Nil {
  let callbacks = case committed_mark() {
    Slot(callbacks) -> [callback, ..callbacks]
    Undefined -> [callback]
  }
  dictionary_put(AlbedoStoreCommitted, Slot(callbacks))
  Nil
}

/// The callbacks registered since the last take, oldest first.
fn take_committed() -> List(fn() -> Nil) {
  case dictionary_erase(AlbedoStoreCommitted) {
    Slot(callbacks) -> list.reverse(callbacks)
    Undefined -> []
  }
}

/// What is registered now, for a transaction to restore if it rolls back.
fn committed_mark() -> Slot(List(fn() -> Nil)) {
  dictionary_get(AlbedoStoreCommitted)
}

fn committed_restore(mark: Slot(List(fn() -> Nil))) -> Nil {
  case mark {
    Undefined -> dictionary_erase(AlbedoStoreCommitted)
    Slot(_) -> dictionary_put(AlbedoStoreCommitted, mark)
  }
  Nil
}

@external(erlang, "erlang", "put")
fn dictionary_put(key: Held, value: Slot(a)) -> Slot(a)

@external(erlang, "erlang", "get")
fn dictionary_get(key: Held) -> Slot(a)

@external(erlang, "erlang", "erase")
fn dictionary_erase(key: Held) -> Slot(a)

@external(erlang, "proc_lib", "get_label")
fn caller_label(pid: process.Pid) -> dynamic.Dynamic
