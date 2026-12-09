//// A trigram index of each transcript row's text, so a search across
//// sessions reads only those that may hold its needle. Rows wait in
//// `transcript_text_pending` until the maintenance sweep indexes them, and
//// triggers send a row back there whenever its payload changes, under any
//// build, so the index never claims a row's text that it does not hold.

import albedo/generated/sql/storage/transcript_text_sql
import albedo/history/conversation
import albedo_env/log
import albedo_sdk/store
import albedo_sdk/tool
import albedo_sdk/transcript_codec as codec
import albedo_sqlite
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import sqlight

/// The index holds only trigrams and the rows they occur in: no copy of the
/// text and no positions, which a candidate filter does not need. Merging
/// eight segments at a time rather than four cuts the backfill by about a
/// third, for a few percent more index.
/// Creates the index with every existing row pending, once. The tables and
/// triggers go in one transaction, so an interrupted start does it again.
pub fn install(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use installed <- result.try(
        transcript_text_sql.installed(db:)
        |> albedo_sqlite.first(missing: "schema unreadable"),
      )
      case installed {
        0 -> transcript_text_sql.install_index(db:)
        _ -> Ok(Nil)
      }
    })
  })
}

/// Indexes the text of pending rows, newest first, in one store turn, and
/// answers how many it indexed: up to `rows` of them, stopping before the
/// payloads read pass `bytes`, though a turn always takes one. A row that
/// does not decode is indexed as no text, as search reads it. A pending row
/// has no entry to replace, since the triggers drop it with the row's text.
pub fn index(
  ledger: store.Store,
  rows: Int,
  bytes: Int,
) -> Result(Int, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() { index_pending_in(db, rows, bytes) })
  })
}

fn index_pending_in(
  db: sqlight.Connection,
  rows: Int,
  bytes: Int,
) -> Result(Int, String) {
  use pending <- result.try(transcript_text_sql.pending(
    db:,
    limit: rows,
    bytes:,
  ))
  case list.last(pending) {
    Error(Nil) -> Ok(0)
    Ok(oldest) -> {
      let entries =
        json.array(pending, fn(row) {
          let text =
            codec.unpack(row.payload, conversation.unread)
            |> result.map(tool.row_text)
            |> result.unwrap("")
          json.preprocessed_array([
            json.int(row.seq),
            json.string(string.lowercase(text)),
          ])
        })
        |> json.to_string
      use _ <- result.try(transcript_text_sql.insert_batch(db:, entries:))
      // The turn took every pending row from `oldest` on.
      use _ <- result.map(transcript_text_sql.clear_pending(
        db:,
        seq: oldest.seq,
      ))
      list.length(pending)
    }
  }
}

/// Indexes pending rows one bounded turn after another while `more()` holds,
/// until none is left or the store closes. Each turn queues behind the writes
/// already waiting.
pub fn drain(ledger: store.Store, more: fn() -> Bool) -> Nil {
  case index(ledger, turn_rows, turn_bytes) {
    Ok(0) -> Nil
    Ok(_) ->
      case more() {
        True -> drain(ledger, more)
        False -> Nil
      }
    Error(error) -> log.warning("transcript text index failed: " <> error)
  }
}

/// Rows and payload bytes per store turn: one turn holds the store for a
/// fraction of a second even when its rows are large.
const turn_rows = 256

const turn_bytes = 262_144
