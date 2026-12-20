import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_paperclips/stats/sql/facts.sql
pub type FactsRow {
  FactsRow(filed: Int, resolved: Int)
}

fn facts_row_decoder() -> decode.Decoder(FactsRow) {
  use filed <- decode.field(0, decode.int)
  use resolved <- decode.field(1, decode.int)
  decode.success(FactsRow(filed:, resolved:))
}

/// Generated from src/albedo_ext_paperclips/stats/sql/facts.sql
pub fn facts(
  db db: sqlight.Connection,
  since since: Int,
  until until: Int,
) -> Result(List(FactsRow), String) {
  albedo_sqlite.rows(
    "SELECT COALESCE(SUM(created_at >= strftime('%Y-%m-%dT%H:%M:%fZ', @since / 1000.0, 'unixepoch') AND created_at < strftime('%Y-%m-%dT%H:%M:%fZ', @until / 1000.0, 'unixepoch')), 0) AS filed, COALESCE(SUM(status = 'resolved' AND updated_at >= strftime('%Y-%m-%dT%H:%M:%fZ', @since / 1000.0, 'unixepoch') AND updated_at < strftime('%Y-%m-%dT%H:%M:%fZ', @until / 1000.0, 'unixepoch')), 0) AS resolved FROM paperclips",
    on: db,
    with: [sqlight.int(since), sqlight.int(until)],
    expecting: facts_row_decoder(),
  )
}
