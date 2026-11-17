//// Image payloads stored once by content hash, out of transcript rows.
////
//// A transcript row keeps an image's hash and metadata; its decoded bytes live
//// in `images`. Loading a session therefore reads references, and a payload is
//// read only while a request body is written, as a deferred body part.
//// Rows are content-addressed, so forks and repeated screenshots share one copy.
//// Payload reads and inserts live in `albedo_sdk/images`; this module
//// keeps the schema, externalizing writes, release, and elision.

import albedo/kernel/cell_codec
import albedo/kernel/cell_storage
import albedo_model as types
import albedo_sdk/core_tables
import albedo_sdk/image_codec
import albedo_sdk/store
import albedo_sdk/transcript_codec
import gleam/bool
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

/// The partial index holds only legacy TEXT payloads, so the boot-time
/// conversion check reads an empty index instead of every image row.
pub const schema =
  "CREATE TABLE IF NOT EXISTS images(hash TEXT PRIMARY KEY,data BLOB NOT NULL); CREATE INDEX IF NOT EXISTS images_text_data ON images(hash) WHERE typeof(data)='text'; CREATE TABLE IF NOT EXISTS image_thumbnails(hash TEXT NOT NULL REFERENCES images(hash) ON DELETE CASCADE,edge INTEGER NOT NULL,mime_type TEXT NOT NULL,data BLOB NOT NULL,PRIMARY KEY(hash,edge)); CREATE TABLE IF NOT EXISTS migrations(name TEXT PRIMARY KEY,applied_at INTEGER NOT NULL);"

/// The reads and writes `core_store.tables` gathers for `sdk/images`.
pub fn operations() -> core_tables.Images {
  core_tables.Images(payload:, insert:)
}

/// Older databases can hold TEXT rows until their startup migration
/// completes, so the text form is read first, then the bytes.
fn payload(
  db: sqlight.Connection,
  hash: String,
) -> Result(Option(core_tables.Payload), String) {
  use text <- result.try(store.rows(
    db,
    "SELECT data FROM images WHERE hash=? AND typeof(data)='text'",
    [sqlight.text(hash)],
    decode.field(0, decode.string, decode.success),
  ))
  case text {
    [data, ..] -> Ok(Some(core_tables.Text(data)))
    [] ->
      store.rows(
        db,
        "SELECT data FROM images WHERE hash=? AND typeof(data)='blob'",
        [sqlight.text(hash)],
        decode.field(0, decode.bit_array, decode.success),
      )
      |> result.map(fn(found) {
        list.first(found)
        |> option.from_result
        |> option.map(core_tables.Bytes)
      })
  }
}

/// A cached fitted thumbnail for `(hash, edge)`, when one has been stored.
pub fn thumbnail(
  ledger: store.Store,
  hash: String,
  edge: Int,
) -> Result(Option(#(String, BitArray)), String) {
  store.snapshot(ledger, fn(db) {
    store.rows(
      db,
      "SELECT mime_type, data FROM image_thumbnails WHERE hash=? AND edge=?",
      [sqlight.text(hash), sqlight.int(edge)],
      {
        use mime_type <- decode.field(0, decode.string)
        use data <- decode.field(1, decode.bit_array)
        decode.success(#(mime_type, data))
      },
    )
    |> result.map(fn(found) {
      case found {
        [entry, ..] -> Some(entry)
        [] -> None
      }
    })
  })
}

/// Stores a derived thumbnail for `(hash, edge)`, keeping any existing row.
pub fn save_thumbnail(
  ledger: store.Store,
  hash: String,
  edge: Int,
  mime_type: String,
  data: BitArray,
) -> Result(Nil, String) {
  store.write(
    ledger,
    "INSERT OR IGNORE INTO image_thumbnails(hash,edge,mime_type,data) VALUES(?,?,?,?)",
    [
      sqlight.text(hash),
      sqlight.int(edge),
      sqlight.text(mime_type),
      sqlight.blob(data),
    ],
  )
}

/// Live writes and the legacy transcript migration share this insertion.
fn insert(
  db: sqlight.Connection,
  blobs: List(#(String, String)),
) -> Result(Nil, String) {
  list.try_each(blobs, fn(blob) {
    store.run(db, "INSERT OR IGNORE INTO images(hash,data) VALUES(?,?)", [
      sqlight.text(blob.0),
      sqlight.blob(decode_base64(blob.1)),
    ])
  })
}

@external(erlang, "base64", "decode")
fn decode_base64(data: String) -> BitArray

/// The input with its inline images replaced by stored references, after
/// writing their payloads. Runs inside the caller's transaction.
pub fn externalize(
  db: sqlight.Connection,
  input: types.Input,
  read: fn(String) -> Result(String, Nil),
) -> Result(types.Input, String) {
  let #(stored, blobs) = image_codec.externalize(input, read)
  use _ <- result.try(insert(db, blobs))
  Ok(stored)
}

/// Hashes the given session's rows reference, read before those rows are
/// deleted so `release` can drop payloads nothing else needs.
pub fn session_hashes(
  db: sqlight.Connection,
  session: String,
) -> Result(List(String), String) {
  store.rows(
    db,
    "SELECT payload FROM transcript WHERE session=? AND instr(payload,CAST('stored_data' AS BLOB))>0",
    [sqlight.text(session)],
    decode.field(0, decode.bit_array, decode.success),
  )
  |> result.map(fn(rows) {
    list.flat_map(rows, image_codec.hashes) |> list.unique
  })
}

/// Deletes payloads no transcript row, pinned prompt, or cell still names.
/// The rows naming images are read through the partial indexes
/// `transcript_images` and `cells_images`, so every query here repeats their
/// `instr` condition; without it SQLite reads every payload in the database.
/// A packed reference holds the hash text verbatim beside its `stored_data`
/// tag, so one read of the tagged rows answers for every candidate.
pub fn release(
  db: sqlight.Connection,
  candidates: List(String),
) -> Result(Nil, String) {
  use <- bool.guard(candidates == [], Ok(Nil))
  let payload = decode.field(0, decode.bit_array, decode.success)
  use rows <- result.try(store.rows(
    db,
    "SELECT payload FROM transcript WHERE instr(payload,CAST('stored_data' AS BLOB))>0 UNION ALL SELECT context FROM session_prompts WHERE kind='pinned'",
    [],
    payload,
  ))
  use cells <- result.try(cell_storage.image_payloads(db))
  let named = image_codec.referenced(list.append(rows, cells), candidates)
  candidates
  |> list.filter(fn(hash) { !list.contains(named, hash) })
  |> list.try_each(fn(hash) {
    use _ <- result.try(
      store.run(db, "DELETE FROM image_thumbnails WHERE hash=?", [
        sqlight.text(hash),
      ]),
    )
    store.run(db, "DELETE FROM images WHERE hash=?", [sqlight.text(hash)])
  })
}

/// Drops the images of tool outputs a committed compaction left out of the
/// prepared request: the row and its Python cell keep their text plus a
/// marker, and payloads nothing else names are released. User uploads stay;
/// their hashes are part of the saved compaction cut.
pub fn elide_evicted(
  ledger: store.Store,
  session: String,
  retained_calls: List(String),
) -> Result(Int, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      elide_rows(db, session, "", [], fn(call) {
        !list.contains(retained_calls, call)
      })
    })
  })
}

/// Drops the images of tool outputs written before `cutoff_ms` the way
/// compaction drops evicted ones, and answers how many rows changed. A session
/// `loaded` holds its history in memory, so it waits for a later sweep; the
/// check runs on the writer, where a starting session registers itself, so
/// none can load between the check and the commit. User uploads stay.
pub fn elide_older_than(
  ledger: store.Store,
  cutoff_ms: Int,
  loaded: fn(String) -> Bool,
) -> Result(Int, String) {
  use sessions <- result.try(store.read(
    ledger,
    "SELECT DISTINCT session FROM transcript WHERE instr(payload,CAST('stored_data' AS BLOB))>0 AND timestamp<?",
    [sqlight.int(cutoff_ms)],
    decode.field(0, decode.string, decode.success),
  ))
  list.try_fold(sessions, 0, fn(total, session) {
    store.query(ledger, fn(db) {
      use <- bool.guard(loaded(session), Ok(0))
      store.transaction(db, fn() {
        elide_rows(
          db,
          session,
          " AND timestamp<?",
          [sqlight.int(cutoff_ms)],
          fn(_) { True },
        )
      })
    })
    |> result.map(fn(count) { total + count })
  })
}

/// Elides the session's tool outputs that still hold a stored image, match
/// `condition` and whose call `drop` accepts.
fn elide_rows(
  db: sqlight.Connection,
  session: String,
  condition: String,
  arguments: List(sqlight.Value),
  drop: fn(String) -> Bool,
) -> Result(Int, String) {
  use rows <- result.try(
    sqlight.query(
      "SELECT seq,payload FROM transcript WHERE session=? AND instr(payload,CAST('stored_data' AS BLOB))>0 AND instr(payload,CAST('tool_output' AS BLOB))>0"
        <> condition,
      db,
      [sqlight.text(session), ..arguments],
      {
        use seq <- decode.field(0, decode.int)
        use payload <- decode.field(1, decode.bit_array)
        decode.success(#(seq, payload))
      },
    )
    |> result.map_error(fn(e) { e.message }),
  )
  let evicted =
    list.filter_map(rows, fn(row) {
      case transcript_codec.elide_tool_images(row.1) {
        Ok(#(call, payload, hashes)) ->
          case drop(call) {
            True -> Ok(#(row.0, session <> "/" <> call, payload, hashes))
            False -> Error(Nil)
          }
        Error(_) -> Error(Nil)
      }
    })
  use _ <- result.try(
    list.try_each(evicted, fn(row) {
      use _ <- result.try(write(
        db,
        "transcript",
        "seq",
        sqlight.int(row.0),
        row.2,
      ))
      elide_cell(db, row.1)
    }),
  )
  use _ <- result.try(release(
    db,
    list.flat_map(evicted, fn(row) { row.3 }) |> list.unique,
  ))
  Ok(list.length(evicted))
}

/// Remove image references from the cell when its tool output is evicted.
fn elide_cell(db: sqlight.Connection, id: String) -> Result(Nil, String) {
  case cell_storage.payloads_of_call(db, id) {
    Ok(rows) ->
      list.try_each(rows, fn(row) {
        case cell_codec.elide_images(row.1) {
          Ok(elided) -> cell_storage.write_payload(db, row.0, elided)
          Error(_) -> Ok(Nil)
        }
      })
    _ -> Ok(Nil)
  }
}

fn write(
  db: sqlight.Connection,
  table: String,
  key: String,
  value: sqlight.Value,
  payload: BitArray,
) -> Result(Nil, String) {
  sqlight.query(
    "UPDATE " <> table <> " SET payload=? WHERE " <> key <> "=?",
    db,
    [sqlight.blob(payload), value],
    decode.dynamic,
  )
  |> result.replace(Nil)
  |> result.map_error(fn(e) { e.message })
}
