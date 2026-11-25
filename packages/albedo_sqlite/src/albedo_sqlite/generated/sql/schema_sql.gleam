import albedo_sqlite
import albedo_sqlite/identifier
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo_sqlite/schema/sql/database_list.sql
pub type DatabaseListRow {
  DatabaseListRow(seq: Int, name: String, file: String)
}

/// Generated from src/albedo_sqlite/schema/sql/database_list.sql
pub fn database_list(
  db db: sqlight.Connection,
) -> Result(List(DatabaseListRow), String) {
  albedo_sqlite.rows("PRAGMA database_list", on: db, with: [], expecting: {
    use seq <- decode.field(0, decode.int)
    use name <- decode.field(1, decode.string)
    use file <- decode.field(2, decode.string)
    decode.success(DatabaseListRow(seq:, name:, file:))
  })
}

/// Generated from src/albedo_sqlite/schema/sql/foreign_keys.sql
pub type ForeignKeysRow {
  ForeignKeysRow(
    id: Int,
    part: Int,
    parent: String,
    source: String,
    target: Option(String),
    on_update: String,
    on_delete: String,
    match: String,
  )
}

/// Generated from src/albedo_sqlite/schema/sql/foreign_keys.sql
pub fn foreign_keys(
  db db: sqlight.Connection,
  name name: String,
) -> Result(List(ForeignKeysRow), String) {
  albedo_sqlite.rows(
    "PRAGMA foreign_key_list( " <> identifier.quote(name) <> " )",
    on: db,
    with: [],
    expecting: {
      use id <- decode.field(0, decode.int)
      use part <- decode.field(1, decode.int)
      use parent <- decode.field(2, decode.string)
      use source <- decode.field(3, decode.string)
      use target <- decode.field(4, decode.optional(decode.string))
      use on_update <- decode.field(5, decode.string)
      use on_delete <- decode.field(6, decode.string)
      use match <- decode.field(7, decode.string)
      decode.success(ForeignKeysRow(
        id:,
        part:,
        parent:,
        source:,
        target:,
        on_update:,
        on_delete:,
        match:,
      ))
    },
  )
}

/// Generated from src/albedo_sqlite/schema/sql/index_columns.sql
pub type IndexColumnsRow {
  IndexColumnsRow(seq: Int, cid: Int, name: Option(String))
}

/// Generated from src/albedo_sqlite/schema/sql/index_columns.sql
pub fn index_columns(
  db db: sqlight.Connection,
  name name: String,
) -> Result(List(IndexColumnsRow), String) {
  albedo_sqlite.rows(
    "PRAGMA index_info( " <> identifier.quote(name) <> " )",
    on: db,
    with: [],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use cid <- decode.field(1, decode.int)
      use name <- decode.field(2, decode.optional(decode.string))
      decode.success(IndexColumnsRow(seq:, cid:, name:))
    },
  )
}

/// Generated from src/albedo_sqlite/schema/sql/indexes.sql
pub type IndexesRow {
  IndexesRow(
    seq: Int,
    name: String,
    is_unique: Int,
    origin: String,
    partial: Int,
  )
}

/// Generated from src/albedo_sqlite/schema/sql/indexes.sql
pub fn indexes(
  db db: sqlight.Connection,
  name name: String,
) -> Result(List(IndexesRow), String) {
  albedo_sqlite.rows(
    "PRAGMA index_list( " <> identifier.quote(name) <> " )",
    on: db,
    with: [],
    expecting: {
      use seq <- decode.field(0, decode.int)
      use name <- decode.field(1, decode.string)
      use is_unique <- decode.field(2, decode.int)
      use origin <- decode.field(3, decode.string)
      use partial <- decode.field(4, decode.int)
      decode.success(IndexesRow(seq:, name:, is_unique:, origin:, partial:))
    },
  )
}

/// Generated from src/albedo_sqlite/schema/sql/table_columns.sql
pub type TableColumnsRow {
  TableColumnsRow(
    cid: Int,
    name: String,
    declared_type: String,
    not_null: Int,
    default_value: Option(String),
    primary_position: Int,
  )
}

/// Generated from src/albedo_sqlite/schema/sql/table_columns.sql
pub fn table_columns(
  db db: sqlight.Connection,
  name name: String,
) -> Result(List(TableColumnsRow), String) {
  albedo_sqlite.rows(
    "PRAGMA table_info( " <> identifier.quote(name) <> " )",
    on: db,
    with: [],
    expecting: {
      use cid <- decode.field(0, decode.int)
      use name <- decode.field(1, decode.string)
      use declared_type <- decode.field(2, decode.string)
      use not_null <- decode.field(3, decode.int)
      use default_value <- decode.field(4, decode.optional(decode.string))
      use primary_position <- decode.field(5, decode.int)
      decode.success(TableColumnsRow(
        cid:,
        name:,
        declared_type:,
        not_null:,
        default_value:,
        primary_position:,
      ))
    },
  )
}

/// Generated from src/albedo_sqlite/schema/sql/table_columns_including_hidden.sql
pub type TableColumnsIncludingHiddenRow {
  TableColumnsIncludingHiddenRow(
    cid: Int,
    name: String,
    declared_type: String,
    not_null: Int,
    default_value: Option(String),
    primary_position: Int,
    hidden: Int,
  )
}

/// Generated from src/albedo_sqlite/schema/sql/table_columns_including_hidden.sql
pub fn table_columns_including_hidden(
  db db: sqlight.Connection,
  name name: String,
) -> Result(List(TableColumnsIncludingHiddenRow), String) {
  albedo_sqlite.rows(
    "PRAGMA table_xinfo( " <> identifier.quote(name) <> " )",
    on: db,
    with: [],
    expecting: {
      use cid <- decode.field(0, decode.int)
      use name <- decode.field(1, decode.string)
      use declared_type <- decode.field(2, decode.string)
      use not_null <- decode.field(3, decode.int)
      use default_value <- decode.field(4, decode.optional(decode.string))
      use primary_position <- decode.field(5, decode.int)
      use hidden <- decode.field(6, decode.int)
      decode.success(TableColumnsIncludingHiddenRow(
        cid:,
        name:,
        declared_type:,
        not_null:,
        default_value:,
        primary_position:,
        hidden:,
      ))
    },
  )
}

/// Generated from src/albedo_sqlite/schema/sql/table_names.sql
pub fn table_names(db db: sqlight.Connection) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT name AS name FROM sqlite_master WHERE type = 'table'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}
