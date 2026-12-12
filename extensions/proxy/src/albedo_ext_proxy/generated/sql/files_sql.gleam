import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_proxy/files/sql/files_named.sql
///   src/albedo_ext_proxy/files/sql/newest_files.sql
///   src/albedo_ext_proxy/files/sql/unused_files.sql
pub type FileRow {
  FileRow(
    id: String,
    profile: String,
    filename: String,
    mime_type: String,
    bytes: Int,
    width: Int,
    height: Int,
    created: Int,
  )
}

fn file_row_decoder() -> decode.Decoder(FileRow) {
  use id <- decode.field(0, decode.string)
  use profile <- decode.field(1, decode.string)
  use filename <- decode.field(2, decode.string)
  use mime_type <- decode.field(3, decode.string)
  use bytes <- decode.field(4, decode.int)
  use width <- decode.field(5, decode.int)
  use height <- decode.field(6, decode.int)
  use created <- decode.field(7, decode.int)
  decode.success(FileRow(
    id:,
    profile:,
    filename:,
    mime_type:,
    bytes:,
    width:,
    height:,
    created:,
  ))
}

/// Generated from src/albedo_ext_proxy/files/sql/delete_file.sql
pub fn delete_file(
  db db: sqlight.Connection,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run("DELETE FROM proxy_files WHERE id = @id", on: db, with: [
    sqlight.text(id),
  ])
}

/// Generated from src/albedo_ext_proxy/files/sql/files_named.sql
pub fn files_named(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(FileRow), String) {
  albedo_sqlite.rows(
    "SELECT id, profile, filename, mime_type, bytes, width, height, created FROM proxy_files WHERE id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))",
    on: db,
    with: [sqlight.text(ids)],
    expecting: file_row_decoder(),
  )
}

/// Generated from src/albedo_ext_proxy/files/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_proxy/files/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS proxy_files (\n  id TEXT PRIMARY KEY NOT NULL,\n  profile TEXT NOT NULL,\n  filename TEXT NOT NULL,\n  mime_type TEXT NOT NULL,\n  bytes INTEGER NOT NULL,\n  width INTEGER NOT NULL,\n  height INTEGER NOT NULL,\n  created INTEGER NOT NULL,\n  last_used INTEGER NOT NULL\n);\nCREATE INDEX IF NOT EXISTS proxy_files_last_used\n  ON proxy_files(last_used);\nCREATE INDEX IF NOT EXISTS proxy_files_created\n  ON proxy_files(created);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_proxy/files/sql/insert_file.sql
pub fn insert_file(
  db db: sqlight.Connection,
  id id: String,
  profile profile: String,
  filename filename: String,
  mime_type mime_type: String,
  bytes bytes: Int,
  width width: Int,
  height height: Int,
  now now: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO proxy_files( id, profile, filename, mime_type, bytes, width, height, created, last_used ) VALUES( @id, @profile, @filename, @mime_type, @bytes, @width, @height, @now, @now )",
    on: db,
    with: [
      sqlight.text(id),
      sqlight.text(profile),
      sqlight.text(filename),
      sqlight.text(mime_type),
      sqlight.int(bytes),
      sqlight.int(width),
      sqlight.int(height),
      sqlight.int(now),
    ],
  )
}

/// Generated from src/albedo_ext_proxy/files/sql/newest_files.sql
pub fn newest_files(
  db db: sqlight.Connection,
  limit limit: Int,
) -> Result(List(FileRow), String) {
  albedo_sqlite.rows(
    "SELECT id, profile, filename, mime_type, bytes, width, height, created FROM proxy_files ORDER BY created DESC, id DESC LIMIT @limit",
    on: db,
    with: [sqlight.int(limit)],
    expecting: file_row_decoder(),
  )
}

/// Generated from src/albedo_ext_proxy/files/sql/touch_files.sql
pub fn touch_files(
  db db: sqlight.Connection,
  now now: Int,
  ids ids: String,
  stale stale: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE proxy_files SET last_used = @now WHERE id IN (SELECT value FROM json_each(CAST(@ids AS TEXT))) AND last_used < @stale",
    on: db,
    with: [sqlight.int(now), sqlight.text(ids), sqlight.int(stale)],
  )
}

/// Generated from src/albedo_ext_proxy/files/sql/unused_files.sql
pub fn unused_files(
  db db: sqlight.Connection,
  cutoff cutoff: Int,
  limit limit: Int,
) -> Result(List(FileRow), String) {
  albedo_sqlite.rows(
    "SELECT id, profile, filename, mime_type, bytes, width, height, created FROM proxy_files WHERE last_used < @cutoff ORDER BY last_used LIMIT @limit",
    on: db,
    with: [sqlight.int(cutoff), sqlight.int(limit)],
    expecting: file_row_decoder(),
  )
}
