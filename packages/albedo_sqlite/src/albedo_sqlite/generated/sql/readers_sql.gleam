import albedo_sqlite
import albedo_sqlite/marmot_script
import sqlight

/// Generated from src/albedo_sqlite/readers/sql/configure.sql
pub fn configure(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sqlite/readers/sql/configure.sql",
      "PRAGMA query_only=ON;\nPRAGMA cache_size=-128;",
    ),
    on: db,
  )
}
