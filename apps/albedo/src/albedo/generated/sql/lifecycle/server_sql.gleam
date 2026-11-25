import albedo_sqlite
import albedo_sqlite/marmot_script
import sqlight

/// Generated from src/albedo/lifecycle/server/sql/claim_home.sql
pub fn claim_home(db db: sqlight.Connection) -> Result(Nil, sqlight.Error) {
  albedo_sqlite.exec_native(
    marmot_script.source(
      "src/albedo/lifecycle/server/sql/claim_home.sql",
      "BEGIN EXCLUSIVE;",
    ),
    on: db,
  )
}
