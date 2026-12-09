//// A pool of read-only SQLite connections, apart from the connection that
//// writes. `run` queues a callback in arrival order and runs it on the next
//// idle connection, which is `query_only`. The pool stops when it is closed,
//// when a connection's process exits, or when the process that started it
//// exits.

import albedo_process
import albedo_process/actor_call
import albedo_sqlite
import albedo_sqlite/generated/sql/readers_sql
import gleam/erlang/atom
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import sqlight

pub opaque type Pool {
  Pool(subject: Subject(Message), owner: process.Pid)
}

type Reader {
  Reader(subject: Subject(ReaderMessage), pid: process.Pid)
}

type Message {
  Read(run: fn(sqlight.Connection) -> Nil)
  Available(Subject(ReaderMessage))
  Close(Subject(Result(Nil, String)))
  OwnerStopped
  ReaderStopped
}

type ReaderMessage {
  Run(run: fn(sqlight.Connection) -> Nil, completed: fn() -> Nil)
  Stop(Subject(Result(Nil, String)))
}

type State {
  State(
    self: Subject(Message),
    readers: List(Subject(ReaderMessage)),
    idle: List(Subject(ReaderMessage)),
    front: List(fn(sqlight.Connection) -> Nil),
    back: List(fn(sqlight.Connection) -> Nil),
    closing: Option(Subject(Result(Nil, String))),
  )
}

/// Open `connection_count` connections to `path`, a file name or a `file:`
/// URI, for the calling process. A connection that cannot be opened or
/// configured is `actor.InitFailed` with SQLite's message, and the ones
/// opened before it are closed. The pool's process is labelled
/// `albedo_sqlite_readers` with the path and count.
pub fn start(
  path: String,
  connection_count: Int,
) -> Result(Pool, actor.StartError) {
  let writer = process.self()
  actor.new_with_initialiser(60_000, fn(self) {
    albedo_process.label(
      atom.create("albedo_sqlite_readers"),
      path <> ":" <> int.to_string(connection_count),
    )
    use started_readers <- result.try(open(path, connection_count, []))
    let selector =
      list.fold(
        started_readers,
        process.new_selector()
          |> process.select(self)
          |> process.select_specific_monitor(process.monitor(writer), fn(_) {
            OwnerStopped
          }),
        fn(selector, reader) {
          process.select_specific_monitor(
            selector,
            process.monitor(reader.pid),
            fn(_) { ReaderStopped },
          )
        },
      )
    let readers = list.map(started_readers, fn(reader) { reader.subject })
    Ok(
      actor.initialised(State(self, readers, readers, [], [], None))
      |> actor.selecting(selector)
      |> actor.returning(Pool(self, process.self())),
    )
  })
  |> actor.on_message(handle)
  |> actor.start
  |> result.map(fn(started) { started.data })
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    OwnerStopped -> actor.stop_abnormal("sqlite pool owner stopped")
    ReaderStopped -> actor.stop_abnormal("sqlite reader stopped")
    Read(work) ->
      case state.closing, state.idle {
        Some(_), _ -> actor.continue(state)
        None, [reader, ..idle] -> {
          dispatch(state.self, reader, work)
          actor.continue(State(..state, idle: idle))
        }
        None, [] -> actor.continue(State(..state, back: [work, ..state.back]))
      }
    Available(reader) -> {
      let #(front, back) = case state.front {
        [] -> #(list.reverse(state.back), [])
        _ -> #(state.front, state.back)
      }
      case front {
        [work, ..rest] -> {
          dispatch(state.self, reader, work)
          actor.continue(State(..state, front: rest, back: back))
        }
        [] -> {
          // Nothing queued: the callbacks just handed on, with what they
          // captured, are garbage the pool would hold until its next read.
          albedo_process.collect_over(131_072)
          settle(
            State(
              ..state,
              idle: list.append(state.idle, [reader]),
              front: [],
              back: [],
            ),
          )
        }
      }
    }
    Close(reply) -> settle(State(..state, closing: Some(reply)))
  }
}

fn settle(state: State) -> actor.Next(State, Message) {
  case state.closing, list.length(state.idle) == list.length(state.readers) {
    Some(reply), True -> {
      process.send(reply, close_readers(state.readers))
      actor.stop()
    }
    _, _ -> actor.continue(state)
  }
}

fn dispatch(
  pool: Subject(Message),
  reader: Subject(ReaderMessage),
  work: fn(sqlight.Connection) -> Nil,
) -> Nil {
  process.send(
    reader,
    Run(work, fn() { process.send(pool, Available(reader)) }),
  )
}

/// The pool's process, for a caller that monitors it.
pub fn owner(pool: Pool) -> process.Pid {
  pool.owner
}

/// Queues a read-only callback and waits for its result, or `Error(Nil)` when
/// the pool closed or stopped before running it.
pub fn run(pool: Pool, run: fn(sqlight.Connection) -> a) -> Result(a, Nil) {
  let monitor = process.monitor(owner(pool))
  let reply = process.new_subject()
  process.send(pool.subject, Read(fn(db) { process.send(reply, run(db)) }))
  let answer =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
    |> process.selector_receive_forever
  process.demonitor_process(monitor)
  answer
}

/// Run the callbacks already queued, then close every connection and stop.
/// Each connection is closed when this returns. The error is the first
/// connection whose close SQLite refused.
/// A callback queued after `close` never runs, and its `run` answers
/// `Error(Nil)` once the pool stops. The caller waits at most five seconds
/// and returns an error if the pool stops or times out.
pub fn close(pool: Pool) -> Result(Nil, String) {
  case actor_call.try_call(pool.subject, 5000, Close) {
    Ok(outcome) -> outcome
    Error(actor_call.CalleeDown) -> Error("sqlite reader pool stopped")
    Error(actor_call.TimedOut) -> Error("sqlite reader pool timed out closing")
  }
}

fn open(
  path: String,
  remaining: Int,
  started: List(Reader),
) -> Result(List(Reader), String) {
  case remaining {
    0 -> Ok(list.reverse(started))
    _ ->
      case start_reader(path) {
        Ok(reader) -> open(path, remaining - 1, [reader, ..started])
        Error(reason) -> {
          let _closed =
            close_readers(list.map(started, fn(reader) { reader.subject }))
          Error(reason)
        }
      }
  }
}

fn start_reader(path: String) -> Result(Reader, String) {
  actor.new_with_initialiser(60_000, fn(subject) {
    use db <- result.try(sqlight.open(path) |> result.map_error(string.inspect))
    case readers_sql.configure(db:) {
      Ok(_) ->
        Ok(
          actor.initialised(db)
          |> actor.returning(Reader(subject, process.self())),
        )
      Error(error) -> {
        let _closed = albedo_sqlite.close(db)
        Error(error)
      }
    }
  })
  |> actor.on_message(fn(db, message) {
    case message {
      Run(run, completed) -> {
        run(db)
        albedo_process.collect_over(131_072)
        completed()
        actor.continue(db)
      }
      Stop(reply) -> {
        process.send(
          reply,
          albedo_sqlite.close(db) |> result.map_error(string.inspect),
        )
        actor.stop()
      }
    }
  })
  |> actor.start
  |> result.map(fn(started) { started.data })
  |> result.map_error(string.inspect)
}

/// Stops every reader and answers the first close that failed, once all
/// have stopped.
fn close_readers(readers: List(Subject(ReaderMessage))) -> Result(Nil, String) {
  let replies =
    list.map(readers, fn(reader) {
      let reply = process.new_subject()
      process.send(reader, Stop(reply))
      reply
    })
  list.map(replies, process.receive_forever)
  |> result.all
  |> result.replace(Nil)
}
