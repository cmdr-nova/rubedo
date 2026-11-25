import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo_sdk/store/sql/begin_group.sql
pub fn begin_group(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/store/sql/begin_group.sql",
      "SAVEPOINT albedo_group;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_sdk/store/sql/begin_memory_snapshot.sql
pub fn begin_memory_snapshot(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/store/sql/begin_memory_snapshot.sql",
      "PRAGMA query_only=ON;\nBEGIN;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_sdk/store/sql/begin_nested.sql
pub fn begin_nested(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/store/sql/begin_nested.sql",
      "SAVEPOINT albedo_transaction;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_sdk/store/sql/begin_read.sql
pub fn begin_read(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source("src/albedo_sdk/store/sql/begin_read.sql", "BEGIN;"),
    on: db,
  )
}

/// Generated from src/albedo_sdk/store/sql/begin_schema.sql
pub fn begin_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/store/sql/begin_schema.sql",
      "SAVEPOINT albedo_schema;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_sdk/store/sql/begin_write.sql
pub fn begin_write(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/store/sql/begin_write.sql",
      "BEGIN IMMEDIATE;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_sdk/store/sql/commit_nested.sql
pub fn commit_nested(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/store/sql/commit_nested.sql",
      "RELEASE albedo_transaction;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_sdk/store/sql/commit_schema.sql
pub fn commit_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/store/sql/commit_schema.sql",
      "RELEASE albedo_schema;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_sdk/store/sql/commit_write.sql
pub fn commit_write(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source("src/albedo_sdk/store/sql/commit_write.sql", "COMMIT;"),
    on: db,
  )
}

/// Generated from src/albedo_sdk/store/sql/configure_writer.sql
pub fn configure_writer(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/store/sql/configure_writer.sql",
      "PRAGMA wal_autocheckpoint=0;\nPRAGMA journal_size_limit=8388608;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_sdk/store/sql/enable_wal.sql
pub fn enable_wal(
  db db: sqlight.Connection,
) -> Result(List(Option(String)), String) {
  albedo_sqlite.rows(
    "PRAGMA journal_mode=WAL",
    on: db,
    with: [],
    expecting: decode.field(0, decode.optional(decode.string), decode.success),
  )
}

/// Generated from src/albedo_sdk/store/sql/end_memory_snapshot.sql
pub fn end_memory_snapshot(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/store/sql/end_memory_snapshot.sql",
      "ROLLBACK;\nPRAGMA query_only=OFF;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_sdk/store/sql/release_group.sql
pub fn release_group(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/store/sql/release_group.sql",
      "RELEASE albedo_group;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_sdk/store/sql/rollback.sql
pub fn rollback(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source("src/albedo_sdk/store/sql/rollback.sql", "ROLLBACK;"),
    on: db,
  )
}

/// Generated from src/albedo_sdk/store/sql/rollback_nested.sql
pub fn rollback_nested(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/store/sql/rollback_nested.sql",
      "ROLLBACK TO albedo_transaction;\nRELEASE albedo_transaction;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_sdk/store/sql/rollback_schema.sql
pub fn rollback_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/store/sql/rollback_schema.sql",
      "ROLLBACK TO albedo_schema;\nRELEASE albedo_schema;",
    ),
    on: db,
  )
}
