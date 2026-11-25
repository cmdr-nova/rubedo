import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo_sqlite/checkpoint/sql/backfill.sql
pub type BackfillRow {
  BackfillRow(busy: Int, log: Int, checkpointed: Int)
}

/// Generated from src/albedo_sqlite/checkpoint/sql/backfill.sql
pub fn backfill(
  db db: sqlight.Connection,
) -> Result(List(BackfillRow), String) {
  albedo_sqlite.rows(
    "PRAGMA wal_checkpoint(PASSIVE)",
    on: db,
    with: [],
    expecting: {
      use busy <- decode.field(0, decode.int)
      use log <- decode.field(1, decode.int)
      use checkpointed <- decode.field(2, decode.int)
      decode.success(BackfillRow(busy:, log:, checkpointed:))
    },
  )
}

/// Generated from src/albedo_sqlite/checkpoint/sql/configure.sql
pub fn configure(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sqlite/checkpoint/sql/configure.sql",
      "PRAGMA synchronous=FULL;\nPRAGMA checkpoint_fullfsync=ON;\nPRAGMA wal_autocheckpoint=0;\nPRAGMA cache_size=-128;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_sqlite/checkpoint/sql/data_version.sql
pub fn data_version(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "PRAGMA data_version",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}
