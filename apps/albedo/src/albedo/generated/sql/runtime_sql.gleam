import albedo_sqlite
import albedo_sqlite/marmot_script
import sqlight

/// Generated from src/albedo/runtime/sql/configure_store.sql
pub fn configure_store(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/runtime/sql/configure_store.sql",
      "PRAGMA synchronous=FULL;\nPRAGMA fullfsync=ON;\nPRAGMA foreign_keys=ON;\nPRAGMA busy_timeout=3000;",
    ),
    on: db,
  )
}
