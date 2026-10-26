//// WAL sync and backfill run separately from committing writers.

import albedo/clock
import gleam/erlang/process.{type Subject}
import gleam/io
import gleam/otp/actor
import gleam/result
import gleam/string
import sqlight

pub opaque type Checkpoint {
  Checkpoint(Subject(Message))
}

type Message {
  Tick
  Close(Subject(Nil))
  WriterStopped
}

pub fn start(path: String) -> Result(Checkpoint, String) {
  let writer = process.self()
  actor.new_with_initialiser(60_000, fn(self) {
    use db <- result.try(sqlight.open(path) |> result.map_error(string.inspect))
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
        let _ = clock.send_after(self, 1000, Tick)
        Ok(
          actor.initialised(#(db, self))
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
    let #(db, self) = state
    case message {
      Tick -> {
        // PASSIVE never waits for a reader or writer lock. A pinned reader
        // leaves frames for the next tick instead of blocking commits.
        case sqlight.exec("PRAGMA wal_checkpoint(PASSIVE)", db) {
          Ok(_) -> Nil
          Error(error) ->
            io.println_error("store: checkpoint: " <> error.message)
        }
        let _ = clock.send_after(self, 1000, Tick)
        actor.continue(state)
      }
      Close(reply) -> {
        let _ = sqlight.close(db)
        process.send(reply, Nil)
        actor.stop()
      }
      WriterStopped -> {
        let _ = sqlight.close(db)
        actor.stop()
      }
    }
  })
  |> actor.start
  |> result.map(fn(started) { started.data })
  |> result.map_error(string.inspect)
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
