import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_artifacts/stats/sql/facts.sql
pub type FactsRow {
  FactsRow(created: Int, versions: Int)
}

fn facts_row_decoder() -> decode.Decoder(FactsRow) {
  use created <- decode.field(0, decode.int)
  use versions <- decode.field(1, decode.int)
  decode.success(FactsRow(created:, versions:))
}

/// Generated from src/albedo_ext_artifacts/stats/sql/facts.sql
pub fn facts(
  db db: sqlight.Connection,
  since since: Int,
  until until: Int,
) -> Result(List(FactsRow), String) {
  albedo_sqlite.rows(
    "SELECT (SELECT COUNT(*) FROM artifacts WHERE created_at >= @since AND created_at < @until) AS created, (SELECT COUNT(*) FROM artifact_versions WHERE created_at >= @since AND created_at < @until) AS versions",
    on: db,
    with: [sqlight.int(since), sqlight.int(until)],
    expecting: facts_row_decoder(),
  )
}
