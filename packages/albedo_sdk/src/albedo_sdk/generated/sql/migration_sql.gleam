import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo_sdk/migration/sql/breaking_migration_table_exists.sql
pub fn breaking_migration_table_exists(
  db db: sqlight.Connection,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT 1 AS present FROM sqlite_master WHERE type = 'table' AND name = 'breaking_migrations'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_sdk/migration/sql/configure_busy_timeout.sql
pub fn configure_busy_timeout(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/migration/sql/configure_busy_timeout.sql",
      "PRAGMA busy_timeout=3000;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_sdk/migration/sql/create_breaking_migrations.sql
pub fn create_breaking_migrations(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/migration/sql/create_breaking_migrations.sql",
      "CREATE TABLE IF NOT EXISTS breaking_migrations (\n  name TEXT PRIMARY KEY,\n  recorded_at INTEGER NOT NULL\n);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_sdk/migration/sql/list_breaking_migrations.sql
pub fn list_breaking_migrations(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT name AS name FROM breaking_migrations ORDER BY name",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_sdk/migration/sql/record_breaking_migration.sql
pub fn record_breaking_migration(
  db db: sqlight.Connection,
  name name: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO breaking_migrations (name, recorded_at) SELECT CAST(@name AS TEXT), unixepoch() WHERE @name IS NOT NULL",
    on: db,
    with: [sqlight.text(name)],
  )
}
