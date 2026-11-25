import albedo_sqlite
import albedo_sqlite/marmot_script
import sqlight

/// Generated from src/albedo_ext_rolling/migrations/observation/sql/drop_observation_table.sql
pub fn drop_observation_table(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_rolling/migrations/observation/sql/drop_observation_table.sql",
      "DROP TABLE IF EXISTS rolling_compaction_observation",
    ),
    on: db,
  )
}
