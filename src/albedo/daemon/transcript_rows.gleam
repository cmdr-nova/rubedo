//// The reads of the `transcript` table, its `continuation_markers`, and the
//// `transcript_text` index that core injects for the SDK's history and
//// search (`core_tables.Transcript`). `albedo/daemon/conversation`,
//// `albedo/daemon/operations`, and `albedo/daemon/transcript_text` own
//// their schema and migrations; `sdk/history` and `sdk/search` check a
//// caller's capabilities before they call these.

import albedo/harness/sdk/core_tables.{type Hits, type Window, Hits}
import albedo/harness/sdk/store
import albedo/harness/sdk/transcript.{
  type Snapshot, type SourceStats, Snapshot, SourceStats,
}
import albedo/harness/sdk/transcript_codec.{type SourceRow}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// The operations `core_store.tables` gathers.
pub fn operations() -> core_tables.Transcript {
  core_tables.Transcript(
    snapshot:,
    source_stats:,
    latest_user_seq:,
    rows_before:,
    seqs:,
    span:,
    image_fits:,
    sources:,
    user_payload:,
    uploads:,
    newest:,
    bounds:,
    window:,
    candidates:,
  )
}

const snapshot_sql =
  "SELECT COALESCE((SELECT MAX(seq) FROM transcript WHERE session=?),0),COALESCE((SELECT MAX(rowid) FROM continuation_markers WHERE session=?),0)"

/// The session's transcript and continuation append boundaries, on the
/// caller's connection.
pub fn snapshot(
  db: sqlight.Connection,
  session: String,
) -> Result(Snapshot, String) {
  store.one(
    db,
    snapshot_sql,
    [sqlight.text(session), sqlight.text(session)],
    {
      use upper <- decode.field(0, decode.int)
      use continuation_upper <- decode.field(1, decode.int)
      decode.success(Snapshot(session, upper, continuation_upper))
    },
    "could not capture history boundary",
  )
}

fn source_stats(
  db: sqlight.Connection,
  snapshot: Snapshot,
  covered: Int,
) -> Result(SourceStats, String) {
  use latest <- result.try(store.one(
    db,
    "SELECT MAX(seq) FROM transcript WHERE session=? AND seq<=? AND row_class IN ('user','image_fit')",
    [
      sqlight.text(snapshot.session),
      sqlight.int(int.min(covered, snapshot.upper)),
    ],
    decode.field(0, decode.optional(decode.int), decode.success),
    "transcript user boundary",
  ))
  use count <- result.try(store.one(
    db,
    "SELECT COUNT(*) FROM transcript WHERE session=? AND seq>? AND seq<=? AND row_class IN ('user','image_fit')",
    [
      sqlight.text(snapshot.session),
      sqlight.int(covered),
      sqlight.int(snapshot.upper),
    ],
    decode.field(0, decode.int, decode.success),
    "transcript user count",
  ))
  use uncovered <- result.try(store.one(
    db,
    "SELECT EXISTS(SELECT 1 FROM transcript WHERE session=? AND seq>? AND seq<=?)",
    [
      sqlight.text(snapshot.session),
      sqlight.int(covered),
      sqlight.int(snapshot.upper),
    ],
    decode.field(0, decode.int, decode.success),
    "transcript uncovered rows",
  ))
  Ok(SourceStats(latest, uncovered == 1, count))
}

fn latest_user_seq(
  db: sqlight.Connection,
  session: String,
  upper: Int,
  nth: Int,
) -> Result(Option(Int), String) {
  store.rows(
    db,
    "SELECT seq FROM transcript WHERE session=? AND seq<=? AND row_class IN ('user','image_fit') ORDER BY seq DESC LIMIT 1 OFFSET ?",
    [sqlight.text(session), sqlight.int(upper), sqlight.int(nth - 1)],
    decode.field(0, decode.int, decode.success),
  )
  |> result.map(fn(rows) { list.first(rows) |> option.from_result })
}

fn rows_before(
  db: sqlight.Connection,
  session: String,
  seq: Int,
) -> Result(Option(#(Int, Int)), String) {
  store.rows(
    db,
    "SELECT MIN(seq),MAX(seq) FROM transcript WHERE session=? AND seq<?",
    [sqlight.text(session), sqlight.int(seq)],
    {
      use first <- decode.field(0, decode.optional(decode.int))
      use last <- decode.field(1, decode.optional(decode.int))
      decode.success(case first, last {
        Some(first), Some(last) -> Some(#(first, last))
        _, _ -> None
      })
    },
  )
  |> result.map(fn(rows) {
    list.first(rows) |> option.from_result |> option.flatten
  })
}

fn seqs(
  db: sqlight.Connection,
  session: String,
  after: Int,
  limit: Int,
) -> Result(List(Int), String) {
  store.rows(
    db,
    "SELECT seq FROM transcript WHERE session=? AND seq>? ORDER BY seq LIMIT ?",
    [sqlight.text(session), sqlight.int(after), sqlight.int(limit)],
    decode.field(0, decode.int, decode.success),
  )
}

fn span(
  db: sqlight.Connection,
  session: String,
  range: #(Int, Int),
) -> Result(Option(#(Int, Int)), String) {
  store.rows(
    db,
    "SELECT (SELECT timestamp FROM transcript WHERE session=?1 AND seq>=?2 ORDER BY seq LIMIT 1),(SELECT timestamp FROM transcript WHERE session=?1 AND seq<=?3 ORDER BY seq DESC LIMIT 1)",
    [sqlight.text(session), sqlight.int(range.0), sqlight.int(range.1)],
    {
      use first <- decode.field(0, decode.optional(decode.int))
      use last <- decode.field(1, decode.optional(decode.int))
      decode.success(#(first, last))
    },
  )
  |> result.map(fn(rows) {
    case rows {
      [#(Some(first), Some(last))] -> Some(#(first, last))
      _ -> None
    }
  })
}

fn seq_payload() -> decode.Decoder(#(Int, BitArray)) {
  use seq <- decode.field(0, decode.int)
  use payload <- decode.field(1, decode.bit_array)
  decode.success(#(seq, payload))
}

fn image_fits(
  db: sqlight.Connection,
  session: String,
  first: Int,
  upper: Int,
) -> Result(List(#(Int, BitArray)), String) {
  store.rows(
    db,
    "SELECT seq,payload FROM transcript WHERE session=? AND seq>=? AND seq<=? AND row_class='image_fit' ORDER BY seq DESC",
    [sqlight.text(session), sqlight.int(first), sqlight.int(upper)],
    seq_payload(),
  )
}

fn sources(
  db: sqlight.Connection,
  session: String,
  after: Int,
  upper: Int,
  limit: Int,
) -> Result(List(SourceRow), String) {
  store.rows(
    db,
    "SELECT seq,payload,timestamp,provider,thought_ms,phase,stamped FROM transcript WHERE session=? AND seq>? AND seq<=? ORDER BY seq LIMIT ?",
    [
      sqlight.text(session),
      sqlight.int(after),
      sqlight.int(upper),
      sqlight.int(limit),
    ],
    transcript_codec.source_row(),
  )
}

fn user_payload(
  db: sqlight.Connection,
  session: String,
  seq: Int,
) -> Result(Option(BitArray), String) {
  store.rows(
    db,
    "SELECT payload FROM transcript WHERE session=? AND seq=? AND row_class='user'",
    [sqlight.text(session), sqlight.int(seq)],
    decode.field(0, decode.bit_array, decode.success),
  )
  |> result.map(fn(rows) { list.first(rows) |> option.from_result })
}

fn uploads(
  db: sqlight.Connection,
  session: String,
  before: Int,
  limit: Int,
) -> Result(List(Int), String) {
  let #(bound, arguments) = case before {
    0 -> #("", [sqlight.text(session)])
    _ -> #(" AND seq<?", [sqlight.text(session), sqlight.int(before)])
  }
  store.rows(
    db,
    "SELECT seq FROM transcript WHERE session=? AND row_class='user' AND instr(payload,CAST('user_image' AS BLOB))>0"
      <> bound
      <> " ORDER BY seq DESC LIMIT ?",
    list.append(arguments, [sqlight.int(limit)]),
    decode.field(0, decode.int, decode.success),
  )
}

fn newest(
  db: sqlight.Connection,
  session: String,
  limit: Int,
) -> Result(List(#(Int, BitArray)), String) {
  store.rows(
    db,
    "SELECT seq,payload FROM transcript WHERE session=? ORDER BY seq DESC LIMIT ?",
    [sqlight.text(session), sqlight.int(limit)],
    seq_payload(),
  )
}

fn bounds(
  db: sqlight.Connection,
  session: String,
) -> Result(#(Int, Int), String) {
  use rows <- result.try(
    store.rows(
      db,
      "SELECT (SELECT COALESCE(MIN(seq),1) FROM transcript WHERE session=?),(SELECT COALESCE(MAX(seq),0) FROM transcript WHERE session=?)",
      [sqlight.text(session), sqlight.text(session)],
      {
        use low <- decode.field(0, decode.int)
        use high <- decode.field(1, decode.int)
        decode.success(#(low, high))
      },
    ),
  )
  case rows {
    [bounds] -> Ok(bounds)
    _ -> Error("could not read transcript bounds")
  }
}

/// A window selects sequences alone, and reads payloads only for the rows
/// whose payload holds the probe, so a rare probe cannot make one call
/// scan the whole transcript.
fn window(db: sqlight.Connection, window: Window) -> Result(Hits, String) {
  let #(comparison, order, boundary) = case window.ascending {
    True -> #(">", "ASC", "MAX")
    False -> #("<", "DESC", "MIN")
  }
  use rows <- result.try(
    store.rows(
      db,
      "WITH page AS MATERIALIZED (SELECT seq FROM transcript WHERE session=? AND seq>=? AND seq<=? AND seq"
        <> comparison
        <> "? ORDER BY seq "
        <> order
        <> " LIMIT ?), hits AS (SELECT seq,payload FROM transcript WHERE seq IN page AND instr(lower(payload),?)>0) SELECT (SELECT COALESCE("
        <> boundary
        <> "(seq),-1) FROM page),hits.seq,hits.payload FROM (SELECT 1) LEFT JOIN hits ON 1 ORDER BY hits.seq "
        <> order,
      [
        sqlight.text(window.session),
        sqlight.int(window.low),
        sqlight.int(window.high),
        sqlight.int(window.cursor),
        sqlight.int(window.rows),
        sqlight.text(window.probe),
      ],
      {
        use cursor <- decode.field(0, decode.int)
        use seq <- decode.field(1, decode.optional(decode.int))
        use payload <- decode.field(2, decode.optional(decode.bit_array))
        decode.success(
          #(cursor, case seq, payload {
            Some(seq), Some(payload) -> Some(#(seq, payload))
            _, _ -> None
          }),
        )
      },
    ),
  )
  case rows {
    [#(last, _), ..] -> Ok(Hits(last, list.filter_map(rows, candidate)))
    [] -> Error("could not read transcript search page")
  }
}

fn candidate(
  row: #(Int, Option(#(Int, BitArray))),
) -> Result(#(Int, BitArray), Nil) {
  option.to_result(row.1, Nil)
}

const candidate_rows_sql =
  "SELECT rowid FROM transcript_text WHERE transcript_text MATCH ? UNION ALL SELECT seq FROM transcript_text_pending"

/// Each trigram is quoted for the index's query syntax, and the session
/// index is smaller than the rows it would otherwise look up one by one.
fn candidates(
  db: sqlight.Connection,
  trigrams: List(String),
  limit: Int,
) -> Result(Option(List(String)), String) {
  let query =
    list.map(trigrams, fn(trigram) {
      "\"" <> string.replace(trigram, "\"", "\"\"") <> "\""
    })
    |> string.join(" AND ")
  use count <- result.try(store.rows(
    db,
    "SELECT COUNT(*) FROM (" <> candidate_rows_sql <> " LIMIT ?)",
    [sqlight.text(query), sqlight.int(limit + 1)],
    decode.field(0, decode.int, decode.success),
  ))
  case count {
    [count] if count <= limit ->
      store.rows(
        db,
        "SELECT DISTINCT session FROM transcript INDEXED BY transcript_session WHERE seq IN ("
          <> candidate_rows_sql
          <> ")",
        [sqlight.text(query)],
        decode.field(0, decode.string, decode.success),
      )
      |> result.map(Some)
    _ -> Ok(None)
  }
}
