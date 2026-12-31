import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/records/storage/transcript/compression/sql/add_pass.sql
pub fn add_pass(
  db db: sqlight.Connection,
  name name: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO history_compression_passes(name) VALUES(@name)",
    on: db,
    with: [sqlight.text(name)],
  )
}

/// Generated from src/albedo/records/storage/transcript/compression/sql/add_saved.sql
pub fn add_saved(
  db db: sqlight.Connection,
  bytes bytes: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE history_compression SET saved=saved+@bytes WHERE id=1",
    on: db,
    with: [sqlight.int(bytes)],
  )
}

/// Generated from src/albedo/records/storage/transcript/compression/sql/advance.sql
pub fn advance(
  db db: sqlight.Connection,
  to to: Int,
  finished finished: Int,
  name name: String,
  from from: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "UPDATE history_compression_passes SET position=@to, finished=@finished WHERE name=@name AND position=@from AND finished=0 RETURNING position",
    on: db,
    with: [
      sqlight.int(to),
      sqlight.int(finished),
      sqlight.text(name),
      sqlight.int(from),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/compression/sql/applied.sql
pub type AppliedRow {
  AppliedRow(transcripts: Int, cells: Int, written: Int)
}

/// Generated from src/albedo/records/storage/transcript/compression/sql/applied.sql
pub fn applied(db db: sqlight.Connection) -> Result(List(AppliedRow), String) {
  albedo_sqlite.rows(
    "SELECT EXISTS(SELECT 1 FROM migrations WHERE name='transcript_sharing') AS transcripts, EXISTS(SELECT 1 FROM migrations WHERE name='cell_packing') AS cells, EXISTS(SELECT 1 FROM transcript) OR EXISTS(SELECT 1 FROM cells) AS written",
    on: db,
    with: [],
    expecting: {
      use transcripts <- decode.field(0, decode.int)
      use cells <- decode.field(1, decode.int)
      use written <- decode.field(2, decode.int)
      decode.success(AppliedRow(transcripts:, cells:, written:))
    },
  )
}

/// Generated from src/albedo/records/storage/transcript/compression/sql/begin.sql
pub fn begin(
  db db: sqlight.Connection,
  choice choice: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO history_compression(id,choice) VALUES(1,@choice)",
    on: db,
    with: [sqlight.text(choice)],
  )
}

/// Generated from src/albedo/records/storage/transcript/compression/sql/choose.sql
pub fn choose(
  db db: sqlight.Connection,
  choice choice: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE history_compression SET choice=@choice, error=NULL WHERE id=1 AND choice<>'done'",
    on: db,
    with: [sqlight.text(choice)],
  )
}

/// Generated from src/albedo/records/storage/transcript/compression/sql/create_tables.sql
pub fn create_tables(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/transcript/compression/sql/create_tables.sql",
      "-- One row says what the person chose; `bytes` is what their old rows take.\nCREATE TABLE IF NOT EXISTS history_compression(\n  id INTEGER PRIMARY KEY CHECK(id=1),\n  choice TEXT NOT NULL CHECK(choice IN ('undecided','keep','compress','done')),\n  bytes INTEGER,\n  saved INTEGER NOT NULL DEFAULT 0,\n  error TEXT\n);\n-- Each pass over the old rows that is still to finish, and how far it got.\nCREATE TABLE IF NOT EXISTS history_compression_passes(\n  name TEXT PRIMARY KEY,\n  position INTEGER NOT NULL DEFAULT 0,\n  through INTEGER NOT NULL DEFAULT 0,\n  finished INTEGER NOT NULL DEFAULT 0\n);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/transcript/compression/sql/finish.sql
pub fn finish(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/transcript/compression/sql/finish.sql",
      "DROP INDEX IF EXISTS transcript_copy_candidates;\nDELETE FROM history_compression_passes;\nUPDATE history_compression SET choice='done', error=NULL WHERE id=1;\nINSERT OR IGNORE INTO migrations(name,applied_at)\nVALUES('transcript_sharing',unixepoch()),('cell_packing',unixepoch());",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/transcript/compression/sql/old_bytes.sql
pub fn old_bytes(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT (SELECT COALESCE(SUM(length(payload)),0) FROM transcript WHERE payload_id IS NULL AND raw_bytes IS NULL AND length(payload)>=64) + (SELECT COALESCE(SUM(octet_length(source)),0) FROM cells WHERE source_frame IS NULL AND octet_length(source)>=512) AS bytes",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/storage/transcript/compression/sql/passes.sql
pub type PassesRow {
  PassesRow(name: String, position: Int, through: Int, finished: Int)
}

/// Generated from src/albedo/records/storage/transcript/compression/sql/passes.sql
pub fn passes(db db: sqlight.Connection) -> Result(List(PassesRow), String) {
  albedo_sqlite.rows(
    "SELECT name AS name, position, through, finished FROM history_compression_passes",
    on: db,
    with: [],
    expecting: {
      use name <- decode.field(0, decode.string)
      use position <- decode.field(1, decode.int)
      use through <- decode.field(2, decode.int)
      use finished <- decode.field(3, decode.int)
      decode.success(PassesRow(name:, position:, through:, finished:))
    },
  )
}

/// Generated from src/albedo/records/storage/transcript/compression/sql/save_bytes.sql
pub fn save_bytes(
  db db: sqlight.Connection,
  bytes bytes: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE history_compression SET bytes=@bytes WHERE id=1",
    on: db,
    with: [sqlight.int(bytes)],
  )
}

/// Generated from src/albedo/records/storage/transcript/compression/sql/save_error.sql
pub fn save_error(
  db db: sqlight.Connection,
  error error: Option(String),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE history_compression SET error=@error WHERE id=1",
    on: db,
    with: [sqlight.nullable(sqlight.text, error)],
  )
}

/// Generated from src/albedo/records/storage/transcript/compression/sql/set_through.sql
pub fn set_through(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE history_compression_passes SET through=COALESCE(CASE name WHEN 'sources' THEN (SELECT MAX(rowid) FROM cells) ELSE (SELECT MAX(seq) FROM transcript) END, 0) WHERE finished=0",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/records/storage/transcript/compression/sql/state.sql
pub type StateRow {
  StateRow(
    choice: String,
    bytes: Option(Int),
    saved: Int,
    error: Option(String),
  )
}

/// Generated from src/albedo/records/storage/transcript/compression/sql/state.sql
pub fn state(db db: sqlight.Connection) -> Result(List(StateRow), String) {
  albedo_sqlite.rows(
    "SELECT choice, bytes, saved, error FROM history_compression WHERE id=1",
    on: db,
    with: [],
    expecting: {
      use choice <- decode.field(0, decode.string)
      use bytes <- decode.field(1, decode.optional(decode.int))
      use saved <- decode.field(2, decode.int)
      use error <- decode.field(3, decode.optional(decode.string))
      decode.success(StateRow(choice:, bytes:, saved:, error:))
    },
  )
}
