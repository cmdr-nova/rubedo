//// Packs the cells saved before their sources were compressed and their
//// outputs shared with the transcript. Readers take a cell in either form, so
//// these passes run while sessions do. `compression` decides when.

import albedo/generated/sql/kernel/migrations/cell_packing_sql as sql
import albedo/kernel/execution/cell_output
import albedo/platform/host/rewrite_page.{type Page, type Span, Page}
import albedo_bytes/packed
import albedo_sdk/store
import gleam/bit_array
import gleam/list
import gleam/option.{Some}
import gleam/result

pub const name = "cell_packing"

/// Installs the triggers that detach a cell's output before its transcript
/// row changes. They must exist before the first shared output.
pub fn install(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, sql.install_links)
}

/// Compresses the next page of cell sources.
pub fn sources(ledger: store.Store, span: Span) -> Result(Page, String) {
  use rows <- result.try(
    store.reading(ledger, sql.sources(
      db: _,
      after: span.after,
      through: span.through,
      limit: rewrite_page.rows,
      bytes: rewrite_page.bytes,
    )),
  )
  use packed <- result.map(rewrite_page.spread(rows, pack_sources))
  let last = list.last(rows) |> result.map(fn(row) { row.position })
  use db <- Page(option.from_result(last))
  use total, #(row, frame) <- list.try_fold(packed, 0)
  sql.store_source(
    db:,
    position: row.position,
    frame: Some(frame),
    expected: row.source,
  )
  |> result.replace(
    total
    + bit_array.byte_size(<<row.source:utf8>>)
    - bit_array.byte_size(frame),
  )
}

fn pack_sources(
  rows: List(sql.SourcesRow),
) -> List(#(sql.SourcesRow, BitArray)) {
  let frames =
    packed.compress_all(list.map(rows, fn(row) { <<row.source:utf8>> }))
  list.zip(rows, frames)
  |> list.filter_map(fn(entry) {
    option.to_result(entry.1, Nil)
    |> result.map(fn(frame) { #(entry.0, frame) })
  })
}

/// Links the next page of tool results to the cells that hold the same
/// output, which then keep only their own fields.
pub fn outputs(ledger: store.Store, span: Span) -> Result(Page, String) {
  use rows <- result.try(
    store.reading(ledger, sql.outputs(
      db: _,
      after: span.after,
      through: span.through,
      limit: rewrite_page.rows,
      bytes: rewrite_page.bytes,
    )),
  )
  use reports <- result.try(
    rewrite_page.spread(rows, fn(rows) {
      list.filter_map(rows, fn(row) {
        cell_output.reported(row.session, row.seq, row.payload)
      })
    }),
  )
  use found <- result.try(
    store.reading(ledger, cell_output.unshared(_, reports)),
  )
  use links <- result.map(
    rewrite_page.spread(found, list.filter_map(_, cell_output.matched)),
  )
  let last = list.last(rows) |> result.map(fn(row) { row.seq })
  Page(option.from_result(last), cell_output.link(_, links))
}
