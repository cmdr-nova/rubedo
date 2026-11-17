//// WAL backfill on a connection of its own, apart from the connection that
//// commits. The writer turns SQLite's automatic checkpoint off and commits
//// with `synchronous=FULL`; this process copies committed frames into the
//// database once the WAL's current cycle holds 4 MiB or its oldest commit is
//// 30 seconds old, with a passive checkpoint that never waits on a reader or
//// the writer. It backfills once more and stops when it is closed or the
//// process that started it exits.

import albedo_clock
import albedo_sqlite
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/io
import gleam/otp/actor
import gleam/result
import gleam/string
import sqlight

/// Backfill once the WAL's current cycle holds this much, so a page every
/// turn rewrites is copied into the database once per many turns.
const backfill_bytes = 4_194_304

/// Backfill commits at the latest this long after the first of them, scaled
/// by `albedo_clock.delay_ms` like the tick that checks it.
const backfill_age_ms = 30_000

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
    /// `PRAGMA data_version` when last read: it changes when another
    /// connection commits.
    version: Int,
    /// When the oldest commit not yet backfilled was seen.
    pending_since: Result(Int, Nil),
    /// The WAL cycle and frame count at the last backfill.
    backfilled: #(BitArray, Int),
  )
}

/// The WAL's current cycle (its header salt), the frames written in it,
/// and the page size, read from the `-wal` file alone. Never open the `-shm`
/// file here: closing a descriptor of it drops every POSIX lock this
/// process's SQLite connections hold on it.
fn wal_frames(wal: String) -> Result(#(BitArray, Int, Int), Nil) {
  case open_file(wal, [Read, Raw, Binary]) {
    Ok(file) -> {
      let counted = count_frames(file)
      let _ = close_file(file)
      counted
    }
    Error(_) -> Error(Nil)
  }
}

fn count_frames(file: File) -> Result(#(BitArray, Int, Int), Nil) {
  case read_at(file, 0, 32) {
    Ok(<<
      _:bytes-size(8),
      page:size(32),
      _:bytes-size(4),
      salt:bytes-size(8),
      _:bytes,
    >>)
      if page > 0
    -> {
      use size <- result.try(
        file_position(file, Eof) |> result.replace_error(Nil),
      )
      let frame = 24 + page
      let max = int.max(0, { size - 32 } / frame)
      Ok(#(salt, last_frame(file, salt, frame, 0, max), page))
    }
    _ -> Error(Nil)
  }
}

/// Frames `0..low-1` carry `salt`; find how many of `0..high-1` do. A
/// restarted WAL overwrites from the start, so a cycle's frames are a prefix
/// and each step reads one frame header's salt.
fn last_frame(
  file: File,
  salt: BitArray,
  frame: Int,
  low: Int,
  high: Int,
) -> Int {
  case low >= high {
    True -> low
    False -> {
      let middle = { low + high } / 2
      case read_at(file, 32 + middle * frame + 8, 8) {
        Ok(found) if found == salt ->
          last_frame(file, salt, frame, middle + 1, high)
        _ -> last_frame(file, salt, frame, low, middle)
      }
    }
  }
}

/// The bytes `file:pread` answers, or `Error(Nil)` at EOF or on failure.
fn read_at(file: File, at: Int, size: Int) -> Result(BitArray, Nil) {
  pread(file, at, size)
  |> decode.run({
    use tag <- decode.field(0, atom.decoder())
    use bytes <- decode.field(1, decode.bit_array)
    case tag == atom.create("ok") {
      True -> decode.success(bytes)
      False -> decode.failure(bytes, "ok")
    }
  })
  |> result.replace_error(Nil)
}

type File

/// `file:open` modes, which these constructors spell as Erlang atoms.
type Mode {
  Read
  Raw
  Binary
}

type Location {
  Eof
}

@external(erlang, "file", "open")
fn open_file(path: String, modes: List(Mode)) -> Result(File, Dynamic)

@external(erlang, "file", "close")
fn close_file(file: File) -> Dynamic

@external(erlang, "file", "pread")
fn pread(file: File, at: Int, size: Int) -> Dynamic

@external(erlang, "file", "position")
fn file_position(file: File, location: Location) -> Result(Int, Dynamic)

/// Start the checkpointer for the calling process, which writes the database.
/// `uri` opens the database read-write; `path` is its file, beside which
/// SQLite keeps the `-wal` file. Nothing here opens the `-shm` file: closing
/// any descriptor of it would drop the POSIX locks this VM's SQLite
/// connections hold on it, and another process would then rebuild it under
/// their memory maps, which kills the VM with SIGBUS. A connection that cannot
/// be opened or configured is `actor.InitFailed` with SQLite's message.
pub fn start(
  uri: String,
  path: String,
) -> Result(Checkpoint, actor.StartError) {
  let writer = process.self()
  actor.new_with_initialiser(60_000, fn(self) {
    use db <- result.try(sqlight.open(uri) |> result.map_error(string.inspect))
    case
      sqlight.exec(
        "PRAGMA synchronous=FULL; PRAGMA checkpoint_fullfsync=ON; PRAGMA wal_autocheckpoint=0; PRAGMA cache_size=-128",
        db,
      )
    {
      Error(error) -> {
        let _ = albedo_sqlite.close(db)
        Error(error.message)
      }
      Ok(_) -> {
        let _ = albedo_clock.send_after(self, tick_ms, Tick)
        let wal = path <> "-wal"
        let state =
          State(db, self, wal, data_version(db), Error(Nil), #(<<>>, 0))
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
        let _ = albedo_clock.send_after(state.self, tick_ms, Tick)
        actor.continue(state)
      }
      Close(reply) -> {
        let _ = backfill(state.db)
        let _ = albedo_sqlite.close(state.db)
        process.send(reply, Nil)
        actor.stop()
      }
      WriterStopped -> {
        let _ = backfill(state.db)
        let _ = albedo_sqlite.close(state.db)
        actor.stop()
      }
    }
  })
  |> actor.start
  |> result.map(fn(started) { started.data })
}

/// Backfills commits once the WAL's current cycle holds `backfill_bytes` or
/// the oldest of them is `backfill_age_ms` old. Every commit already synced
/// the WAL, so waiting costs no durability.
fn tick(state: State) -> State {
  let at = albedo_clock.monotonic_ms()
  let version = data_version(state.db)
  let pending_since = case state.pending_since, version == state.version {
    Ok(since), _ -> Ok(since)
    Error(Nil), True -> Error(Nil)
    Error(Nil), False -> Ok(at)
  }
  let cycle = wal_frames(state.wal)
  // Over the size bound, a cycle keeps being backfilled while it gains
  // frames: a reader that kept the writer from restarting the WAL after the
  // last backfill must not leave it growing until the age bound.
  let over = case cycle, state.backfilled {
    Ok(#(salt, frames, page)), #(last, done) if salt == last ->
      frames > done && frames * page >= backfill_bytes
    Ok(#(_, frames, page)), _ -> frames * page >= backfill_bytes
    Error(Nil), _ -> False
  }
  let due = case pending_since {
    Error(Nil) -> False
    Ok(since) -> at - since >= albedo_clock.delay_ms(backfill_age_ms) || over
  }
  case due {
    False -> State(..state, version:, pending_since:)
    True ->
      case backfill(state.db) {
        // A reader still on older frames: try again next tick.
        False -> State(..state, version:, pending_since:)
        True ->
          State(
            ..state,
            version:,
            pending_since: Error(Nil),
            backfilled: case cycle {
              Ok(#(salt, frames, _)) -> #(salt, frames)
              Error(Nil) -> state.backfilled
            },
          )
      }
  }
}

fn data_version(db: sqlight.Connection) -> Int {
  case
    sqlight.query(
      "PRAGMA data_version",
      db,
      [],
      decode.field(0, decode.int, decode.success),
    )
  {
    Ok([version]) -> version
    _ -> -1
  }
}

/// Whether every WAL frame reached the database. PASSIVE never waits for a
/// reader or writer lock, so a pinned reader leaves frames for a later tick
/// instead of blocking commits.
fn backfill(db: sqlight.Connection) -> Bool {
  let counts = {
    use log <- decode.field(1, decode.int)
    use done <- decode.field(2, decode.int)
    decode.success(log == done)
  }
  case sqlight.query("PRAGMA wal_checkpoint(PASSIVE)", db, [], counts) {
    Ok([complete]) -> complete
    Ok(_) -> False
    Error(error) -> {
      io.println_error("albedo_sqlite checkpoint: " <> error.message)
      False
    }
  }
}

/// The checkpointer's process, for a caller that monitors it.
pub fn owner(checkpoint: Checkpoint) -> process.Pid {
  let Checkpoint(subject) = checkpoint
  let assert Ok(pid) = process.subject_owner(subject)
  pid
}

/// Backfill what is left, close the connection, and stop. The connection is
/// closed when this returns.
pub fn close(checkpoint: Checkpoint) -> Nil {
  let Checkpoint(subject) = checkpoint
  let reply = process.new_subject()
  process.send(subject, Close(reply))
  process.receive_forever(reply)
}
