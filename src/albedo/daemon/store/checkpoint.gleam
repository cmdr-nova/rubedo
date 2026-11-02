//// WAL sync and backfill run separately from committing writers.

import albedo/clock
import gleam/erlang/process.{type Subject}
import gleam/io
import gleam/otp/actor
import gleam/result
import gleam/string
import sqlight

/// Backfill once this much WAL is waiting, so a page every turn rewrites is
/// copied into the database once per many turns rather than once per turn.
const backfill_bytes = 4_194_304

/// Backfill a smaller WAL once the writer has been quiet this long.
const quiet_ms = 30_000

const tick_ms = 1000

pub opaque type Checkpoint {
  Checkpoint(Subject(Message))
}

type Message {
  Tick
  Close(Subject(Nil))
  WriterStopped
}

type State {
  State(
    db: sqlight.Connection,
    self: Subject(Message),
    wal: String,
    shm: String,
    synced: Int,
    seen: Int,
    changed_at: Int,
  )
}

/// Where the WAL stands, from SQLite's wal-index header: a counter every
/// commit bumps, the frames written, the frames backfilled, and the page size.
type Progress {
  Progress(change: Int, frames: Int, backfilled: Int, page: Int)
}

@external(erlang, "albedo_wal", "progress")
fn read_progress(shm: String) -> Result(#(Int, Int, Int, Int), Nil)

@external(erlang, "albedo_wal", "sync")
fn sync(wal: String) -> Result(Nil, String)

fn progress(shm: String) -> Result(Progress, Nil) {
  use #(change, frames, backfilled, page) <- result.map(read_progress(shm))
  Progress(change, frames, backfilled, page)
}

/// `uri` opens the database; `path` is its file, beside which SQLite keeps
/// the `-wal` and `-shm` files.
pub fn start(uri: String, path: String) -> Result(Checkpoint, String) {
  let writer = process.self()
  actor.new_with_initialiser(60_000, fn(self) {
    use db <- result.try(sqlight.open(uri) |> result.map_error(string.inspect))
    case
      sqlight.exec(
        "PRAGMA synchronous=NORMAL; PRAGMA wal_autocheckpoint=0; PRAGMA cache_size=-128",
        db,
      )
    {
      Error(error) -> {
        let _ = sqlight.close(db)
        Error(error.message)
      }
      Ok(_) -> {
        let _ = clock.send_after(self, tick_ms, Tick)
        let state = State(db, self, path <> "-wal", path <> "-shm", -1, -1, 0)
        Ok(
          actor.initialised(state)
          |> actor.selecting(
            process.new_selector()
            |> process.select(self)
            |> process.select_specific_monitor(process.monitor(writer), fn(_) {
              WriterStopped
            }),
          )
          |> actor.returning(Checkpoint(self)),
        )
      }
    }
  })
  |> actor.on_message(fn(state, message) {
    case message {
      Tick -> {
        let state = tick(state)
        let _ = clock.send_after(state.self, tick_ms, Tick)
        actor.continue(state)
      }
      Close(reply) -> {
        backfill(state.db)
        let _ = sqlight.close(state.db)
        process.send(reply, Nil)
        actor.stop()
      }
      WriterStopped -> {
        backfill(state.db)
        let _ = sqlight.close(state.db)
        actor.stop()
      }
    }
  })
  |> actor.start
  |> result.map(fn(started) { started.data })
  |> result.map_error(string.inspect)
}

/// Every tick syncs the WAL if a commit landed since the last sync, so a
/// commit is as durable as when every tick backfilled; it backfills only
/// once enough WAL waits or the writer has gone quiet. An unreadable
/// wal-index falls back to backfilling every tick.
fn tick(state: State) -> State {
  case progress(state.shm) {
    Error(Nil) -> {
      backfill(state.db)
      state
    }
    Ok(now) -> {
      let at = clock.monotonic_ms()
      let changed_at = case now.change == state.seen {
        True -> state.changed_at
        False -> at
      }
      let waiting = now.frames - now.backfilled
      let due =
        waiting > 0
        && {
          waiting * now.page >= backfill_bytes || at - changed_at >= quiet_ms
        }
      case due, now.change == state.synced {
        // The checkpoint syncs the WAL before it backfills.
        True, _ -> backfill(state.db)
        False, True -> Nil
        False, False ->
          case sync(state.wal) {
            Ok(Nil) -> Nil
            Error(error) -> io.println_error("store: wal sync: " <> error)
          }
      }
      State(..state, synced: now.change, seen: now.change, changed_at:)
    }
  }
}

// PASSIVE never waits for a reader or writer lock. A pinned reader leaves
// frames for a later tick instead of blocking commits.
fn backfill(db: sqlight.Connection) -> Nil {
  case sqlight.exec("PRAGMA wal_checkpoint(PASSIVE)", db) {
    Ok(_) -> Nil
    Error(error) -> io.println_error("store: checkpoint: " <> error.message)
  }
}

pub fn owner(checkpoint: Checkpoint) -> process.Pid {
  let Checkpoint(subject) = checkpoint
  let assert Ok(pid) = process.subject_owner(subject)
  pid
}

pub fn close(checkpoint: Checkpoint) -> Nil {
  let Checkpoint(subject) = checkpoint
  let reply = process.new_subject()
  process.send(subject, Close(reply))
  process.receive_forever(reply)
}
