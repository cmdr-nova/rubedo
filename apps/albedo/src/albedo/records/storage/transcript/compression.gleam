//// Whether old saved history is compressed, and the worker that compresses it.
////
//// Rows are compressed as they are written. The ones saved before that are
//// readable as they are, so startup leaves them alone: `prepare` only notes
//// that there are some. Nothing rewrites them until a person says so with
//// `choose`, and the worker then runs beside the sessions, a page per
//// transaction, saving how far it got so a restart carries on.

import albedo/generated/sql/records/storage/transcript/compression_sql as sql
import albedo/kernel/migrations/cell_packing
import albedo/platform/host/disk
import albedo/platform/host/rewrite_page.{type Page, type Span, Span}
import albedo/records/storage/transcript/transcript_payloads
import albedo_clock
import albedo_process
import albedo_process/subscriptions
import albedo_sdk/log
import albedo_sdk/store
import albedo_sqlite
import gleam/bool
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import sqlight

/// Old rows that take less than this are left alone without a question.
pub const worth_asking_bytes = 16_777_216

pub type State {
  /// Nothing old is left to compress, or how much there is is not known yet.
  Settled
  /// The person has not said what to do with `bytes` of old rows.
  Undecided(bytes: Int)
  /// The old rows stay as they are. `choose` can still compress them.
  Kept(bytes: Int)
  Running(bytes: Int, percent: Int)
  /// The worker stopped. Choosing to compress again, or a restart, retries.
  Failed(bytes: Int, percent: Int, reason: String)
  /// The passes finished and took `saved` bytes out of the rows.
  Compressed(saved: Int)
}

pub type Choice {
  Compress
  Keep
}

/// Startup's part: the tables, the triggers new rows rely on, and a note of
/// which passes the home still needs. It rewrites no rows. A home with
/// nothing saved needs none, nor does one an earlier build finished.
pub fn prepare(ledger: store.Store) -> Result(Nil, String) {
  store.writing(ledger, fn(db) {
    use <- store.transaction(db)
    use _ <- result.try(sql.create_tables(db:))
    use begun <- result.try(sql.state(db:))
    use <- bool.guard(begun != [], Ok(Nil))
    use applied <- result.try(
      sql.applied(db:) |> albedo_sqlite.first(missing: "migrations unreadable"),
    )
    let passes =
      list.append(
        case applied.transcripts {
          0 -> [transcripts, copies]
          _ -> []
        },
        case applied.cells {
          0 -> [sources, outputs]
          _ -> []
        },
      )
    use _ <- result.try(case applied.transcripts {
      0 -> transcript_payloads.install_triggers(db)
      _ -> Ok(Nil)
    })
    case applied.written, passes {
      0, _ | _, [] -> {
        use _ <- result.try(sql.begin(db:, choice: "done"))
        sql.finish(db:)
      }
      _, _ -> {
        use _ <- result.try(sql.begin(db:, choice: "undecided"))
        list.try_each(passes, sql.add_pass(db:, name: _))
      }
    }
  })
}

pub fn state(ledger: store.Store) -> Result(State, String) {
  store.reading(ledger, read_state)
}

fn read_state(db: sqlight.Connection) -> Result(State, String) {
  use saved <- result.try(sql.state(db:))
  use passes <- result.map(sql.passes(db:))
  case saved {
    [] -> Settled
    [row, ..] -> {
      let percent = progress(passes)
      case row.choice, row.bytes, row.error {
        "done", _, _ if row.saved > 0 -> Compressed(row.saved)
        "done", _, _ | _, None, _ -> Settled
        "undecided", Some(bytes), _ -> Undecided(bytes)
        "compress", Some(bytes), None -> Running(bytes, percent)
        "compress", Some(bytes), Some(reason) -> Failed(bytes, percent, reason)
        _, Some(bytes), _ -> Kept(bytes)
      }
    }
  }
}

/// Records the person's choice and wakes the worker. Compressing covers every
/// row saved so far. Keeping them stops a run after its current page. Neither
/// changes a home that is already done.
pub fn choose(ledger: store.Store, choice: Choice) -> Result(State, String) {
  use state <- result.map(
    store.writing(ledger, fn(db) {
      use <- store.transaction(db)
      use _ <- result.try(case choice {
        Compress -> {
          use _ <- result.try(sql.set_through(db:))
          sql.choose(db:, choice: "compress")
        }
        Keep -> sql.choose(db:, choice: "keep")
      })
      read_state(db)
    }),
  )
  subscriptions.publish(namespace, chosen)
  state
}

const namespace = "albedo/records/storage/transcript/compression"

const chosen = "chosen"

const transcripts = "transcripts"

const copies = "copies"

const sources = "sources"

const outputs = "outputs"

/// The passes in the order they run, with each one's rough share of the time.
/// Outputs compare against the rows the first two leave.
const order = [
  #(transcripts, 55),
  #(copies, 10),
  #(sources, 10),
  #(outputs, 25),
]

fn pass(name: String) -> fn(store.Store, Span) -> Result(Page, String) {
  case name {
    "transcripts" -> transcript_payloads.compress
    "copies" -> transcript_payloads.share_copies
    "sources" -> cell_packing.sources
    _ -> cell_packing.outputs
  }
}

fn progress(passes: List(sql.PassesRow)) -> Int {
  let #(done, total) =
    list.fold(order, #(0, 0), fn(sum, entry) {
      case list.find(passes, fn(pass) { pass.name == entry.0 }) {
        Error(Nil) -> sum
        Ok(pass) -> {
          let covered = case pass.finished, pass.through {
            0, through -> entry.1 * 1000 * pass.position / int.max(1, through)
            _, _ -> entry.1 * 1000
          }
          #(sum.0 + covered, sum.1 + entry.1 * 1000)
        }
      }
    })
  int.min(99, done * 100 / int.max(1, total))
}

/// Measures the old rows once, then runs the passes whenever the person has
/// chosen to. Returns when they are finished or the store closes. A second
/// worker, as after a registry restart, only repeats work: a page moves its
/// pass on from where it was read or not at all.
pub fn work(ledger: store.Store, database: String) -> Nil {
  albedo_process.lower_priority()
  case store.writing(ledger, sql.save_error(db: _, error: None)) {
    Error(_) -> Nil
    Ok(Nil) ->
      case measure(ledger) {
        Ok(Nil) -> watch(ledger, database <> "-wal", wal_step_bytes)
        Error(reason) -> log.warning("old history was not measured: " <> reason)
      }
  }
}

fn measure(ledger: store.Store) -> Result(Nil, String) {
  use saved <- result.try(store.reading(ledger, sql.state))
  case saved {
    [row, ..] if row.choice != "done" && row.bytes == None -> {
      use bytes <- result.try(
        store.reading(ledger, sql.old_bytes)
        |> albedo_sqlite.first(missing: "transcript size unreadable"),
      )
      store.writing(ledger, fn(db) {
        use <- store.transaction(db)
        use _ <- result.try(sql.save_bytes(db:, bytes:))
        use state <- result.try(read_state(db))
        case state {
          Undecided(_) if bytes < worth_asking_bytes ->
            sql.choose(db:, choice: "keep")
          _ -> Ok(Nil)
        }
      })
    }
    _ -> Ok(Nil)
  }
}

/// A missed wake is looked for again this often.
const look_again_ms = 3_600_000

fn watch(ledger: store.Store, wal: String, pause_at: Int) -> Nil {
  // Subscribed before the read, so a choice made in between still wakes it.
  let wake = subscriptions.subscribe(namespace, chosen)
  case state(ledger) {
    Ok(Running(..)) -> {
      subscriptions.close(wake)
      case run(ledger, wal, pause_at) {
        Ok(pause_at) -> watch(ledger, wal, pause_at)
        Error(reason) -> {
          log.warning("compressing old history stopped: " <> reason)
          use Nil <- when_saved(ledger, reason)
          watch(ledger, wal, pause_at)
        }
      }
    }
    Ok(Undecided(_)) | Ok(Kept(_)) | Ok(Failed(..)) -> {
      subscriptions.wait(wake, look_again_ms)
      watch(ledger, wal, pause_at)
    }
    Ok(Settled) | Ok(Compressed(_)) | Error(_) -> subscriptions.close(wake)
  }
}

/// Goes on once the reason is saved. A store that cannot save it has closed.
fn when_saved(
  ledger: store.Store,
  reason: String,
  next: fn(Nil) -> Nil,
) -> Nil {
  store.writing(ledger, sql.save_error(db: _, error: Some(reason)))
  |> result.map(next)
  |> result.unwrap(Nil)
}

/// Runs the first unfinished pass until it ends or the choice changes, or
/// finishes the home when none is left. Answers the next `pause_at`.
fn run(ledger: store.Store, wal: String, pause_at: Int) -> Result(Int, String) {
  use passes <- result.try(store.reading(ledger, sql.passes))
  let next =
    list.find_map(order, fn(entry) {
      list.find(passes, fn(pass) { pass.name == entry.0 && pass.finished == 0 })
    })
  case next {
    Error(Nil) ->
      store.writing(ledger, fn(db) {
        store.transaction(db, fn() { sql.finish(db:) })
      })
      |> result.replace(pause_at)
    Ok(row) -> {
      use _ <- result.try(case row.name == transcripts && row.position == 0 {
        True -> store.writing(ledger, transcript_payloads.index_copies)
        False -> Ok(Nil)
      })
      let read = pass(row.name)
      use first <- result.try(read(ledger, Span(row.position, row.through)))
      advance(ledger, row, read, first, wal, pause_at)
    }
  }
}

/// Saves `ready` while the page after it is made ready, and goes on to that.
fn advance(
  ledger: store.Store,
  row: sql.PassesRow,
  read: fn(store.Store, Span) -> Result(Page, String),
  ready: Page,
  wal: String,
  pause_at: Int,
) -> Result(Int, String) {
  let following =
    option.map(ready.last, fn(last) {
      ahead(fn() { read(ledger, Span(last, row.through)) })
    })
  let saved =
    store.writing(ledger, fn(db) {
      use <- store.transaction(db)
      use bytes <- result.try(ready.save(db))
      use _ <- result.try(sql.add_saved(db:, bytes:))
      use moved <- result.try(sql.advance(
        db:,
        to: option.unwrap(ready.last, row.through),
        finished: case ready.last {
          Some(_) -> 0
          None -> 1
        },
        name: row.name,
        from: row.position,
      ))
      use <- bool.guard(
        moved == [],
        Error("another run moved the " <> row.name <> " pass"),
      )
      sql.state(db:)
    })
  // Received either way, so no answer is left in this process's mailbox.
  let following = option.map(following, process.receive_forever)
  use state <- result.try(saved)
  let pause_at = let_backfill(wal, pause_at)
  case following, ready.last, state {
    Some(next), Some(last), [sql.StateRow(choice: "compress", ..)] -> {
      use next <- result.try(next)
      let row = sql.PassesRow(..row, position: last)
      advance(ledger, row, read, next, wal, pause_at)
    }
    _, _, _ -> Ok(pause_at)
  }
}

/// Runs `make` in a linked process, so stopping the worker stops it too.
fn ahead(make: fn() -> a) -> process.Subject(a) {
  let answer = process.new_subject()
  process.spawn(fn() {
    albedo_process.lower_priority()
    process.send(answer, make())
  })
  answer
}

/// Without a pause the write-ahead log can only grow, because its backfill
/// never catches up with the next page, and on a large home it would reach
/// gigabytes. So each time it grows by this much, one longer pause lets the
/// backfill finish and SQLite start the log over.
const wal_step_bytes = 536_870_912

const backfill_ms = 2000

fn let_backfill(wal: String, pause_at: Int) -> Int {
  let size =
    disk.regular_file(wal)
    |> result.map(fn(file) { file.size })
    |> result.unwrap(0)
  case size >= pause_at {
    True -> {
      albedo_clock.sleep(backfill_ms)
      size + wal_step_bytes
    }
    False -> int.min(pause_at, size + wal_step_bytes)
  }
}
