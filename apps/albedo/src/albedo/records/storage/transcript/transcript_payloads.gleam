//// Rewrites the transcript rows saved before payloads were compressed. Every
//// reader takes a row in either form, so these passes run while sessions do.
//// `compression` decides when.

import albedo/generated/sql/kernel/migrations/cell_packing_sql
import albedo/generated/sql/records/history/conversation_sql
import albedo/generated/sql/records/storage/transcript/transcript_payloads_sql
import albedo/generated/sql/records/storage/transcript/transcript_text_sql
import albedo/platform/host/rewrite_page.{type Page, type Span, Page}
import albedo_sdk/store
import albedo_sdk/transcript_codec
import gleam/bit_array
import gleam/bool
import gleam/json
import gleam/list
import gleam/option
import gleam/result
import gleam/set
import sqlight

/// Installs the triggers that let rows share a stored body, in place of the
/// ones an older build left.
pub fn install_triggers(db: sqlight.Connection) -> Result(Nil, String) {
  without_rewrite_triggers(db, fn() { Ok(Nil) })
}

/// The index `share_copies` finds equal rows with, kept while the passes run.
pub fn index_copies(db: sqlight.Connection) -> Result(Nil, String) {
  transcript_payloads_sql.index_copies(db:)
}

type Repacked {
  Repacked(seq: Int, read: BitArray, saved: transcript_codec.Stored)
}

/// Repacks the next page of inline rows, plain ones and older frames alike.
/// No row grows.
pub fn compress(ledger: store.Store, span: Span) -> Result(Page, String) {
  use rows <- result.try(
    store.reading(ledger, transcript_payloads_sql.candidates(
      db: _,
      after: span.after,
      through: span.through,
      limit: rewrite_page.rows,
      bytes: rewrite_page.bytes,
    )),
  )
  use smaller <- result.map(rewrite_page.spread(rows, repack))
  let last = list.last(rows) |> result.map(fn(row) { row.seq })
  use db <- Page(option.from_result(last))
  use <- bool.guard(smaller == [], Ok(0))
  without_rewrite_triggers(db, fn() { write(db, smaller) })
  |> result.replace(
    list.fold(smaller, 0, fn(total, row) {
      total
      + bit_array.byte_size(row.read)
      - bit_array.byte_size(row.saved.payload)
    }),
  )
}

fn repack(rows: List(transcript_payloads_sql.CandidatesRow)) -> List(Repacked) {
  let readable =
    list.filter_map(rows, fn(row) {
      use plain <- result.map(transcript_codec.stored_row(row.payload))
      #(row, plain)
    })
  let packed = transcript_codec.store_all(list.map(readable, fn(row) { row.1 }))
  list.map2(readable, packed, fn(row, saved) {
    Repacked({ row.0 }.seq, { row.0 }.payload, saved)
  })
  |> list.filter(fn(row) {
    bit_array.byte_size(row.saved.payload) < bit_array.byte_size(row.read)
  })
}

fn write(db: sqlight.Connection, rows: List(Repacked)) -> Result(Nil, String) {
  let #(packed, new) =
    rewrite_page.joined(list.map(rows, fn(row) { row.saved.payload }))
  let #(read, old) = rewrite_page.joined(list.map(rows, fn(row) { row.read }))
  transcript_payloads_sql.repack_rows(
    db:,
    packed:,
    read:,
    rows: list.zip(rows, list.zip(new, old))
      |> json.array(fn(entry) {
        let #(row, #(new, old)) = entry
        json.preprocessed_array([
          json.int(row.seq),
          json.nullable(row.saved.raw_bytes, json.int),
          json.int(new.0),
          json.int(new.1),
          json.int(old.0),
          json.int(old.1),
        ])
      })
      |> json.to_string,
  )
}

/// Shares the next page of frames equal to an earlier row's, as forks from
/// before shared bodies left them. A row that changed since the read no
/// longer matches the body and stays as it is.
pub fn share_copies(ledger: store.Store, span: Span) -> Result(Page, String) {
  use rows <- result.map(
    store.reading(ledger, transcript_payloads_sql.copies(
      db: _,
      after: span.after,
      through: span.through,
      limit: rewrite_page.rows,
      bytes: rewrite_page.bytes,
    )),
  )
  let last = list.last(rows) |> result.map(fn(row) { row.seq })
  let copies =
    list.filter_map(rows, fn(row) {
      use original <- result.map(option.to_result(row.original, Nil))
      #(row.seq, original, row.size)
    })
  use db <- Page(option.from_result(last))
  use <- bool.guard(copies == [], Ok(0))
  let pairs =
    list.map(copies, fn(copy) { #(copy.1, copy.1) })
    |> list.unique
    |> list.append(list.map(copies, fn(copy) { #(copy.0, copy.1) }))
    |> json.array(fn(pair) { json.array([pair.0, pair.1], json.int) })
    |> json.to_string
  use _ <- result.try(transcript_payloads_sql.save_originals(db:, pairs:))
  use linked <- result.map(transcript_payloads_sql.link_copies(db:, pairs:))
  let linked = set.from_list(linked)
  use total, #(seq, _, size) <- list.fold(copies, 0)
  case set.contains(linked, seq) {
    True -> total + size
    False -> total
  }
}

/// A compressed row still says the same thing, so the triggers that drop its
/// search entry and record a rewrite must not see it. The caller's
/// transaction puts them back if `run` fails.
fn without_rewrite_triggers(
  db: sqlight.Connection,
  run: fn() -> Result(Nil, String),
) -> Result(Nil, String) {
  use linked <- result.try(transcript_payloads_sql.output_trigger(db:))
  use _ <- result.try(transcript_payloads_sql.pause_rewrite_triggers(db:))
  use _ <- result.try(run())
  use _ <- result.try(conversation_sql.track_rewritten_rows(db:))
  use _ <- result.try(transcript_text_sql.reindex_rewritten_rows(db:))
  // A home upgraded straight from inline cells has no links yet.
  case linked {
    [] -> Ok(Nil)
    _ -> cell_packing_sql.install_links(db:)
  }
}
