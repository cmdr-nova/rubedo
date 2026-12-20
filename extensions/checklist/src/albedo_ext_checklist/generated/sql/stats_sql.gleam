import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_checklist/stats/sql/facts.sql
pub type FactsRow {
  FactsRow(checked: Int)
}

fn facts_row_decoder() -> decode.Decoder(FactsRow) {
  use checked <- decode.field(0, decode.int)
  decode.success(FactsRow(checked:))
}

/// Generated from src/albedo_ext_checklist/stats/sql/facts.sql
pub fn facts(
  db db: sqlight.Connection,
  since since: Int,
  until until: Int,
) -> Result(List(FactsRow), String) {
  albedo_sqlite.rows(
    "SELECT COUNT(*) AS checked FROM checklist_items WHERE done = 1 AND created_at >= strftime('%Y-%m-%dT%H:%M:%fZ', @since / 1000.0, 'unixepoch') AND created_at < strftime('%Y-%m-%dT%H:%M:%fZ', @until / 1000.0, 'unixepoch')",
    on: db,
    with: [sqlight.int(since), sqlight.int(until)],
    expecting: facts_row_decoder(),
  )
}
