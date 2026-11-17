//// Cell source and terminal results survive kernel loss. Never replay automatically.

import albedo/cell_title
import albedo/harness/kernel as python
import albedo/harness/kernel/cell_codec
import albedo/harness/kernel/cell_status
import albedo/harness/sdk/images
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import albedo_bytes/ids
import albedo_model as types
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub type Cell {
  Cell(
    id: String,
    session: String,
    source: String,
    started: Bool,
    parent: Option(String),
    outcome: Option(Result(python.Outcome, python.Error)),
  )
}

/// started is committed before evaluation. An unfinished started cell has unknown effects.
pub fn initialise(ledger: storage.Storage) -> Result(Nil, String) {
  storage.query(ledger, fn(db) {
    use _ <- result.try(store.exec(
      db,
      "CREATE TABLE IF NOT EXISTS cells (
      id TEXT PRIMARY KEY, session TEXT NOT NULL, source TEXT NOT NULL,
      status TEXT NOT NULL CHECK(status IN ('saved','finished')),
      started INTEGER NOT NULL DEFAULT 0 CHECK(started IN (0,1)),
      parent TEXT REFERENCES cells(id),
      payload BLOB,
      created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
      CHECK((status='saved' AND payload IS NULL) OR (status='finished' AND payload IS NOT NULL))
    ); CREATE INDEX IF NOT EXISTS cells_session ON cells(session); CREATE INDEX IF NOT EXISTS cells_images ON cells(session) WHERE payload IS NOT NULL AND instr(payload,CAST('stored_data' AS BLOB))>0; CREATE INDEX IF NOT EXISTS cells_parent ON cells(parent) WHERE parent IS NOT NULL; CREATE TABLE IF NOT EXISTS cell_traces(id TEXT PRIMARY KEY REFERENCES cells(id),payload BLOB NOT NULL);",
    ))
    store.add_columns(db, "cells", [#("start_call", "TEXT")])
  })
}

pub fn begin(
  ledger: storage.Storage,
  session: String,
  code: String,
) -> Result(String, String) {
  begin_named(ledger, ids.random_hex(16), session, code)
}

/// The id a tool call's cell is saved under, without saving it: the cell is
/// written with the frame that executes it, or by `settle` when it never ran.
pub fn name_call(
  ledger: storage.Storage,
  session: String,
  call_id: String,
  code: String,
) -> Result(String, String) {
  use _ <- result.try(within_limit(code))
  let primary = session <> "/" <> call_id
  case exists(ledger, primary) {
    True -> Ok(primary <> "-" <> ids.random_hex(16))
    False -> Ok(primary)
  }
}

/// Whether a cell with this id already exists in storage.
fn exists(ledger: storage.Storage, id: String) -> Bool {
  case
    storage.read(
      ledger,
      "SELECT 1 FROM cells WHERE id=?",
      [sqlight.text(id)],
      decode.field(0, decode.int, decode.success),
    )
  {
    Ok([_]) -> True
    _ -> False
  }
}

fn begin_named(
  ledger: storage.Storage,
  id: String,
  session: String,
  code: String,
) -> Result(String, String) {
  use _ <- result.try(within_limit(code))
  storage.write(
    ledger,
    "INSERT INTO cells(id,session,source,status) VALUES(?,?,?,'saved')",
    [sqlight.text(id), sqlight.text(session), sqlight.text(code)],
  )
  |> result.map(fn(_) { id })
}

/// One update that must claim exactly one still-saved cell; `lost` names
/// what the claim found instead.
fn claim(
  ledger: storage.Storage,
  update: String,
  values: List(sqlight.Value),
  lost: String,
) -> Result(Nil, String) {
  use rows <- result.try(
    storage.query(ledger, fn(db) {
      store.rows(db, update, values, decode.dynamic)
    }),
  )
  case rows {
    [_] -> Ok(Nil)
    _ -> Error(lost)
  }
}

pub fn finish(
  ledger: storage.Storage,
  id: String,
  outcome: Result(python.Outcome, python.Error),
) -> Result(Nil, String) {
  storage.query(ledger, fn(db) {
    store.transaction(db, fn() { finish_in(ledger, db, id, outcome) })
  })
}

fn finish_in(
  ledger: storage.Storage,
  db: sqlight.Connection,
  id: String,
  outcome: Result(python.Outcome, python.Error),
) -> Result(Nil, String) {
  use saved <- result.try(case outcome {
    Ok(finished) ->
      images.store_images(ledger, db, finished.images)
      |> result.map(fn(stored) {
        Ok(python.Outcome(..finished, images: stored))
      })
    Error(_) -> Ok(outcome)
  })
  use rows <- result.try(store.rows(
    db,
    "UPDATE cells SET status='finished',payload=? WHERE id=? AND status='saved' RETURNING id",
    [sqlight.blob(cell_codec.pack(saved)), sqlight.text(id)],
    decode.dynamic,
  ))
  case rows {
    [_] -> Ok(Nil)
    _ -> Error(already_finished)
  }
}

/// Why `settle` refused an outcome: the journal holds one for the cell already.
pub const already_finished = "cell already finished or missing"

/// Record how an execution ended, unless it has not: a cell that outlived
/// its deadline while out of reach, or returns early as backgrounded, stays
/// started until the kernel records its final result. `traces` (cell id and
/// trace) are saved in the same commit, and so is the cell itself (session,
/// source) when `unsaved` names one that may not have reached the kernel.
pub fn settle(
  ledger: storage.Storage,
  id: String,
  outcome: Result(python.Outcome, python.Error),
  traces: List(#(String, Dynamic)),
  unsaved: Option(#(String, String)),
) -> Result(Nil, String) {
  let finished = case outcome {
    Error(python.Detached) -> False
    Ok(python.Outcome(status: cell_status.Backgrounded, ..)) -> False
    _ -> True
  }
  use <- bool.guard(!finished && traces == [] && unsaved == None, Ok(Nil))
  storage.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(case unsaved {
        Some(#(session, source)) ->
          store.run(
            db,
            "INSERT OR IGNORE INTO cells(id,session,source,status) VALUES(?,?,?,'saved')",
            [sqlight.text(id), sqlight.text(session), sqlight.text(source)],
          )
        None -> Ok(Nil)
      })
      use _ <- result.try(case finished {
        True -> finish_in(ledger, db, id, outcome)
        False -> Ok(Nil)
      })
      list.try_each(traces, fn(trace) { save_trace_in(db, trace.0, trace.1) })
    })
  })
}

/// Image references a session's cells hold; collect before deleting their rows.
/// Only core calls this: it reads through a raw connection, which no
/// capability check covers, so the `albedo_extension_raw_store` lint
/// refuses it in extension code.
pub fn session_hashes(
  db: sqlight.Connection,
  session: String,
) -> Result(List(String), String) {
  store.rows(
    db,
    "SELECT payload FROM cells WHERE session=? AND payload IS NOT NULL AND instr(payload,CAST('stored_data' AS BLOB))>0",
    [sqlight.text(session)],
    decode.field(0, decode.bit_array, decode.success),
  )
  |> result.map(fn(rows) {
    list.flat_map(rows, cell_codec.hashes) |> list.unique
  })
}

/// Finds the newest cell for a tool call: exact base id, or the newest
/// suffixed cell when a provider reuses tool call ids across turns.
pub fn find_call(
  ledger: storage.Storage,
  base_id: String,
) -> Result(Cell, String) {
  use rows <- result.try(storage.read(
    ledger,
    // A range, not LIKE, so the primary key finds the suffixed cells.
    "SELECT id FROM cells WHERE id=? OR (id>=? AND id<?) ORDER BY rowid DESC LIMIT 1",
    [
      sqlight.text(base_id),
      sqlight.text(base_id <> "-"),
      sqlight.text(base_id <> "."),
    ],
    decode.field(0, decode.string, decode.success),
  ))
  use id <- result.try(
    list.first(rows) |> result.replace_error("cell not found"),
  )
  get(ledger, id)
}

/// The cell `id`. Its session's journal is that session's history, so a
/// handle bound to another session needs the capability
/// (`capability.session_functions`).
pub fn get(ledger: storage.Storage, id: String) -> Result(Cell, String) {
  let decoder = {
    use session <- decode.field(0, decode.string)
    use source <- decode.field(1, decode.string)
    use payload <- decode.field(2, decode.optional(decode.bit_array))
    use started <- decode.field(3, sqlight.decode_bool())
    use parent <- decode.field(4, decode.optional(decode.string))
    decode.success(#(session, source, payload, started, parent))
  }
  use rows <- result.try(storage.read(
    ledger,
    "SELECT session,source,payload,started,parent FROM cells WHERE id=?",
    [sqlight.text(id)],
    decoder,
  ))
  use #(session, source, payload, started, parent) <- result.try(
    list.first(rows) |> result.replace_error("cell not found"),
  )
  use _ <- result.try(permitted(ledger, "get", session))
  case payload {
    None -> Ok(Cell(id, session, source, started, parent, None))
    Some(payload) ->
      cell_codec.unpack(payload, images.reader(ledger))
      |> result.replace_error("invalid or unsupported cell payload")
      |> result.map(fn(outcome) {
        Cell(id, session, source, started, parent, Some(outcome))
      })
  }
}

/// This session's started cells that never recorded an end: still running,
/// or ended with their kernel. Newest first, as `(id, source)`.
pub fn unfinished(
  ledger: storage.Storage,
  session: String,
) -> Result(List(#(String, String)), String) {
  use _ <- result.try(permitted(ledger, "unfinished", session))
  let decoder = {
    use id <- decode.field(0, decode.string)
    use source <- decode.field(1, decode.string)
    decode.success(#(id, source))
  }
  storage.read(
    ledger,
    "SELECT id,source FROM cells WHERE session=? AND status='saved' AND started=1 ORDER BY rowid DESC",
    [sqlight.text(session)],
    decoder,
  )
}

/// This session's cells, newest first, at most `limit` of them.
pub fn recent(
  ledger: storage.Storage,
  session: String,
  limit: Int,
) -> Result(List(Cell), String) {
  use _ <- result.try(permitted(ledger, "recent", session))
  use ids <- result.try(storage.read(
    ledger,
    "SELECT id FROM cells WHERE session=? ORDER BY rowid DESC LIMIT ?",
    [sqlight.text(session), sqlight.int(limit)],
    decode.field(0, decode.string, decode.success),
  ))
  list.try_map(ids, get(ledger, _))
}

/// The cell's title comment or first nonempty code line, cut to 120 graphemes.
pub fn first_line(source: String) -> String {
  cell_title.first_line(source)
}

/// Marks a saved cell started for the kernel's host call `call`. The same
/// call asking again (a kernel resending it after a reattach or a daemon
/// restart) is answered again; any other start of a started cell is refused,
/// so a cell's code never runs twice.
pub fn mark_started(
  ledger: storage.Storage,
  id: String,
  call: Option(String),
) -> Result(Nil, String) {
  claim(
    ledger,
    "UPDATE cells SET started=1,start_call=?2 WHERE id=?1 AND status='saved' AND (started=0 OR (?2 IS NOT NULL AND start_call=?2)) RETURNING id",
    [sqlight.text(id), sqlight.nullable(sqlight.text, call)],
    "cell already started or unavailable",
  )
}

/// Cell source never exceeds 1 MiB, saved or rewritten.
fn within_limit(source: String) -> Result(Nil, String) {
  case string.byte_size(source) <= 1_048_576 {
    True -> Ok(Nil)
    False -> Error("cell source exceeds 1 MiB")
  }
}

fn rewritten(
  original: Cell,
  replacements: List(#(String, String)),
) -> Result(String, String) {
  list.try_fold(replacements, original.source, fn(source, replacement) {
    let #(old, new) = replacement
    use _ <- result.try(case old {
      "" -> Error("replacement requires nonempty old text")
      _ -> Ok(Nil)
    })
    use changed <- result.try(case string.split(source, old) {
      [before, after] -> Ok(before <> new <> after)
      [_] -> Error(missed(source, old))
      _ ->
        Error("replacement must match exactly once; inspect cells.read first")
    })
    use _ <- result.try(within_limit(changed))
    Ok(changed)
  })
}

/// The error for old text the cell does not contain, naming a difference in
/// whitespace alone when that is all that separates them.
fn missed(source: String, old: String) -> String {
  let base = "replacement must match exactly once; inspect cells.read first"
  case string.contains(squash(source), squash(old)) {
    True ->
      base
      <> ". The text is there, but whitespace differs (indentation, tabs,"
      <> " trailing spaces or line endings)"
    False -> base
  }
}

fn squash(text: String) -> String {
  text
  |> string.replace("\r", " ")
  |> string.replace("\t", " ")
  |> string.replace("\n", " ")
  |> string.split(" ")
  |> list.filter(fn(word) { word != "" })
  |> string.join(" ")
}

/// The rewritten source of a dry run: nothing is saved and nothing may execute.
pub fn draft(
  ledger: storage.Storage,
  id: String,
  replacements: List(#(String, String)),
) -> Result(String, String) {
  use original <- result.try(get(ledger, id))
  rewritten(original, replacements)
}

/// Exact sequential replacements produce a new immutable cell, never change the original.
pub fn prepare(
  ledger: storage.Storage,
  id: String,
  replacements: List(#(String, String)),
  allow_partial: Bool,
) -> Result(Cell, String) {
  use original <- result.try(get(ledger, id))
  use _ <- result.try(case original.started && !allow_partial {
    True ->
      Error(
        "cell execution started; inspect side effects, then use allow_partial=True to explicitly permit replay",
      )
    False -> Ok(Nil)
  })
  use source <- result.try(rewritten(original, replacements))
  let new_id = ids.random_hex(16)
  use _ <- result.try(
    storage.write(
      ledger,
      "INSERT INTO cells(id,session,source,status,parent) VALUES(?,?,?,'saved',?)",
      [
        sqlight.text(new_id),
        sqlight.text(original.session),
        sqlight.text(source),
        sqlight.text(id),
      ],
    ),
  )
  Ok(Cell(new_id, original.session, source, False, Some(id), None))
}

fn save_trace_in(
  db: sqlight.Connection,
  id: String,
  value: Dynamic,
) -> Result(Nil, String) {
  store.run(db, "INSERT OR REPLACE INTO cell_traces(id,payload) VALUES(?,?)", [
    sqlight.text(id),
    sqlight.blob(cell_codec.pack_trace(value)),
  ])
}

pub fn trace(ledger: storage.Storage, id: String) -> Option(Json) {
  saved_trace(ledger, id) |> option.map(types.encode_value)
}

/// The trace saved for cell `id`, as the kernel sent it. `None` as well
/// when the handle may not read the cell's session.
pub fn saved_trace(ledger: storage.Storage, id: String) -> Option(Dynamic) {
  storage.read(
    ledger,
    "SELECT t.payload,c.session FROM cell_traces t JOIN cells c ON c.id=t.id WHERE t.id=?",
    [sqlight.text(id)],
    {
      use payload <- decode.field(0, decode.bit_array)
      use session <- decode.field(1, decode.string)
      decode.success(#(payload, session))
    },
  )
  |> result.replace_error(Nil)
  |> result.try(list.first)
  |> result.try(fn(row) {
    permitted(ledger, "saved_trace", row.1)
    |> result.replace_error(Nil)
    |> result.try(fn(_) { cell_codec.unpack_trace(row.0) })
  })
  |> option.from_result
}

/// History captures retrieve the selected cells on their existing connection.
/// A missing journal table is absence; a failed read or corrupt trace is an
/// error, so the caller cannot install an incomplete successful snapshot.
/// Only core calls this: it reads through a raw connection, which no
/// capability check covers, so the `albedo_extension_raw_store` lint
/// refuses it in extension code.
pub fn traces_in(
  db: sqlight.Connection,
  ids: List(String),
) -> Result(List(#(String, Json)), String) {
  case ids {
    [] -> Ok([])
    _ -> {
      use tables <- result.try(store.rows(
        db,
        "SELECT name FROM sqlite_master WHERE type='table' AND name='cell_traces'",
        [],
        decode.field(0, decode.string, decode.success),
      ))
      case tables {
        [] -> Ok([])
        _ -> {
          let placeholders = list.map(ids, fn(_) { "?" }) |> string.join(",")
          use rows <- result.try(
            store.rows(
              db,
              "SELECT id,payload FROM cell_traces WHERE id IN ("
                <> placeholders
                <> ")",
              list.map(ids, sqlight.text),
              {
                use id <- decode.field(0, decode.string)
                use payload <- decode.field(1, decode.bit_array)
                decode.success(#(id, payload))
              },
            ),
          )
          list.try_map(rows, fn(row) {
            cell_codec.unpack_trace(row.1)
            |> result.map(fn(value) { #(row.0, types.encode_value(value)) })
            |> result.replace_error("invalid saved cell trace")
          })
        }
      }
    }
  }
}

/// `storage.permit_session` for this module's `function`, which reads
/// `session`'s stored history (`capability.session_functions`).
fn permitted(
  ledger: storage.Storage,
  function: String,
  session: String,
) -> Result(Nil, String) {
  storage.permit_session(
    ledger,
    "albedo/harness/kernel/journal",
    function,
    session,
  )
}
