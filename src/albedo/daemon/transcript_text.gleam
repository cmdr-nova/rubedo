//// A trigram index of each transcript row's text, so a search across
//// sessions reads only those that may hold its needle. Rows wait in
//// `transcript_text_pending` until the maintenance sweep indexes them, and
//// triggers send a row back there whenever its payload changes, under any
//// build, so the index never claims a row's text that it does not hold.

import albedo/daemon/conversation
import albedo/harness/sdk/store
import albedo/harness/sdk/tool
import albedo/harness/sdk/transcript_codec as codec
import gleam/dynamic/decode
import gleam/io
import gleam/list
import gleam/result
import gleam/string
import sqlight

/// The index holds only trigrams and the rows they occur in: no copy of the
/// text and no positions, which a candidate filter does not need. Merging
/// eight segments at a time rather than four cuts the backfill by about a
/// third, for a few percent more index.
const schema =
  "CREATE VIRTUAL TABLE transcript_text USING fts5(text,tokenize='trigram',detail='none',content='',contentless_delete=1);
INSERT INTO transcript_text(transcript_text,rank) VALUES('automerge',8);
CREATE TABLE IF NOT EXISTS transcript_text_pending(seq INTEGER PRIMARY KEY);
INSERT INTO transcript_text_pending(seq) SELECT seq FROM transcript;
CREATE TRIGGER IF NOT EXISTS transcript_text_insert AFTER INSERT ON transcript BEGIN INSERT OR IGNORE INTO transcript_text_pending(seq) VALUES(NEW.seq); END;
CREATE TRIGGER IF NOT EXISTS transcript_text_update AFTER UPDATE OF payload ON transcript BEGIN DELETE FROM transcript_text WHERE rowid=OLD.seq; INSERT OR IGNORE INTO transcript_text_pending(seq) VALUES(NEW.seq); END;
CREATE TRIGGER IF NOT EXISTS transcript_text_delete AFTER DELETE ON transcript BEGIN DELETE FROM transcript_text WHERE rowid=OLD.seq; DELETE FROM transcript_text_pending WHERE seq=OLD.seq; END;"

/// Creates the index with every existing row pending, once. The tables and
/// triggers go in one transaction, so an interrupted start does it again.
pub fn install(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use installed <- result.try(store.one(
        db,
        "SELECT COUNT(*) FROM sqlite_master WHERE name='transcript_text'",
        [],
        decode.field(0, decode.int, decode.success),
        "schema unreadable",
      ))
      case installed {
        0 -> store.exec(db, schema)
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
    store.transaction(db, fn() {
      use pending <- result.try(
        store.rows(
          db,
          "SELECT seq,payload FROM transcript WHERE seq IN (SELECT seq FROM (SELECT seq,size,SUM(size) OVER (ORDER BY seq DESC) AS through FROM (SELECT p.seq,length(t.payload) AS size FROM transcript_text_pending p JOIN transcript t ON t.seq=p.seq ORDER BY p.seq DESC LIMIT ?)) WHERE through-size<?) ORDER BY seq DESC",
          [sqlight.int(rows), sqlight.int(bytes)],
          {
            use seq <- decode.field(0, decode.int)
            use payload <- decode.field(1, decode.bit_array)
            decode.success(#(seq, payload))
          },
        ),
      )
      case list.last(pending) {
        Error(Nil) -> Ok(0)
        Ok(#(oldest, _)) -> {
          let values =
            list.flat_map(pending, fn(row) {
              let text =
                codec.unpack(row.1, conversation.unread)
                |> result.map(tool.row_text)
                |> result.unwrap("")
              [sqlight.int(row.0), sqlight.text(string.lowercase(text))]
            })
          use _ <- result.try(store.run(
            db,
            "INSERT INTO transcript_text(rowid,text) VALUES "
              <> list.repeat("(?,?)", list.length(pending))
            |> string.join(","),
            values,
          ))
          // The turn took every pending row from `oldest` on.
          use _ <- result.map(
            store.run(db, "DELETE FROM transcript_text_pending WHERE seq>=?", [
              sqlight.int(oldest),
            ]),
          )
          list.length(pending)
        }
      }
    })
  })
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
    Error(error) -> io.println_error("transcript text index failed: " <> error)
  }
}

/// Rows and payload bytes per store turn: one turn holds the store for a
/// fraction of a second even when its rows are large.
const turn_rows = 256

const turn_bytes = 262_144
