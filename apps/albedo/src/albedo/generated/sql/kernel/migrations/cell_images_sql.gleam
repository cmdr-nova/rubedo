import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/kernel/migrations/cell_images/sql/applied.sql
pub fn applied(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT 1 AS present FROM migrations WHERE name='cell_images'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/kernel/migrations/cell_images/sql/legacy_image_page.sql
pub type LegacyImagePageRow {
  LegacyImagePageRow(row_id: Int, payload: BitArray)
}

/// Generated from src/albedo/kernel/migrations/cell_images/sql/legacy_image_page.sql
pub fn legacy_image_page(
  db db: sqlight.Connection,
  after after: Int,
) -> Result(List(LegacyImagePageRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(rowid AS INTEGER) AS row_id, payload AS payload FROM cells WHERE rowid > (@after + 0) AND payload IS NOT NULL AND instr(payload, CAST('image' AS BLOB)) > 0 ORDER BY rowid LIMIT 16",
    on: db,
    with: [sqlight.int(after)],
    expecting: {
      use row_id <- decode.field(0, decode.int)
      use payload <- decode.field(1, decode.bit_array)
      decode.success(LegacyImagePageRow(row_id:, payload:))
    },
  )
}

/// Generated from src/albedo/kernel/migrations/cell_images/sql/record_applied.sql
pub fn record_applied(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO migrations(name,applied_at) VALUES('cell_images',unixepoch())",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/kernel/migrations/cell_images/sql/rewrite_image_payload.sql
pub fn rewrite_image_payload(
  db db: sqlight.Connection,
  payload payload: Option(BitArray),
  row_id row_id: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE cells SET payload = @payload WHERE rowid = (@row_id + 0)",
    on: db,
    with: [sqlight.nullable(sqlight.blob, payload), sqlight.int(row_id)],
  )
}
