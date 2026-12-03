import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_paperclips/ledger/sql/create.sql
///   src/albedo_ext_paperclips/ledger/sql/delete_at_revision.sql
///   src/albedo_ext_paperclips/ledger/sql/get.sql
///   src/albedo_ext_paperclips/ledger/sql/list.sql
///   src/albedo_ext_paperclips/ledger/sql/page.sql
///   src/albedo_ext_paperclips/ledger/sql/resolve.sql
///   src/albedo_ext_paperclips/ledger/sql/update_at_revision.sql
pub type VentRow {
  VentRow(
    id: Int,
    title: String,
    topic: String,
    message: String,
    suggestion: String,
    reply: String,
    status: String,
    session: Option(String),
    cwd: String,
    created_at: String,
    resolution: String,
    resolved_by: Option(String),
    revision: Int,
    updated_at: String,
  )
}

fn vent_row_decoder() -> decode.Decoder(VentRow) {
  use id <- decode.field(0, decode.int)
  use title <- decode.field(1, decode.string)
  use topic <- decode.field(2, decode.string)
  use message <- decode.field(3, decode.string)
  use suggestion <- decode.field(4, decode.string)
  use reply <- decode.field(5, decode.string)
  use status <- decode.field(6, decode.string)
  use session <- decode.field(7, decode.optional(decode.string))
  use cwd <- decode.field(8, decode.string)
  use created_at <- decode.field(9, decode.string)
  use resolution <- decode.field(10, decode.string)
  use resolved_by <- decode.field(11, decode.optional(decode.string))
  use revision <- decode.field(12, decode.int)
  use updated_at <- decode.field(13, decode.string)
  decode.success(VentRow(
    id:,
    title:,
    topic:,
    message:,
    suggestion:,
    reply:,
    status:,
    session:,
    cwd:,
    created_at:,
    resolution:,
    resolved_by:,
    revision:,
    updated_at:,
  ))
}

/// Generated from src/albedo_ext_paperclips/ledger/sql/create.sql
pub fn create(
  db db: sqlight.Connection,
  cwd cwd: String,
  title title: String,
  topic topic: String,
  message message: String,
  suggestion suggestion: String,
  session session: Option(String),
) -> Result(List(VentRow), String) {
  albedo_sqlite.rows(
    "INSERT INTO paperclips(cwd,title,topic,message,suggestion,session) VALUES(@cwd,@title,@topic,@message,@suggestion,@session) RETURNING id,title,topic,message,suggestion,reply,status,session,cwd,created_at,resolution,resolved_by,revision,updated_at",
    on: db,
    with: [
      sqlight.text(cwd),
      sqlight.text(title),
      sqlight.text(topic),
      sqlight.text(message),
      sqlight.text(suggestion),
      sqlight.nullable(sqlight.text, session),
    ],
    expecting: vent_row_decoder(),
  )
}

/// Generated from src/albedo_ext_paperclips/ledger/sql/delete_at_revision.sql
pub fn delete_at_revision(
  db db: sqlight.Connection,
  id id: Int,
  revision revision: Int,
) -> Result(List(VentRow), String) {
  albedo_sqlite.rows(
    "DELETE FROM paperclips WHERE id=@id AND revision=@revision RETURNING id,title,topic,message,suggestion,reply,status,session,cwd,created_at,resolution,resolved_by,revision,updated_at",
    on: db,
    with: [sqlight.int(id), sqlight.int(revision)],
    expecting: vent_row_decoder(),
  )
}

/// Generated from src/albedo_ext_paperclips/ledger/sql/get.sql
pub fn get(
  db db: sqlight.Connection,
  id id: Int,
) -> Result(List(VentRow), String) {
  albedo_sqlite.rows(
    "SELECT id,title,topic,message,suggestion,reply,status,session,cwd,created_at,resolution,resolved_by,revision,updated_at FROM paperclips WHERE id=@id",
    on: db,
    with: [sqlight.int(id)],
    expecting: vent_row_decoder(),
  )
}

/// Generated from src/albedo_ext_paperclips/ledger/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_paperclips/ledger/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS paperclips (\n id INTEGER PRIMARY KEY AUTOINCREMENT,\n topic TEXT NOT NULL CHECK(topic IN ('harness','workflow','bug','user','other')),\n title TEXT NOT NULL DEFAULT '',\n message TEXT NOT NULL CHECK(length(trim(message)) > 0),\n suggestion TEXT NOT NULL DEFAULT '',\n reply TEXT NOT NULL DEFAULT '',\n resolution TEXT NOT NULL DEFAULT '',\n resolved_by TEXT,\n status TEXT NOT NULL DEFAULT 'open' CHECK(status IN ('open','acknowledged','resolved','dismissed')),\n session TEXT,\n cwd TEXT NOT NULL,\n created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),\n revision INTEGER NOT NULL DEFAULT 1,\n updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))\n);\nCREATE INDEX IF NOT EXISTS paperclips_session ON paperclips(session);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_paperclips/ledger/sql/list.sql
pub fn list(
  db db: sqlight.Connection,
  limit limit: Int,
) -> Result(List(VentRow), String) {
  albedo_sqlite.rows(
    "SELECT id,title,topic,message,suggestion,reply,status,session,cwd,created_at,resolution,resolved_by,revision,updated_at FROM paperclips ORDER BY id DESC LIMIT @limit",
    on: db,
    with: [sqlight.int(limit)],
    expecting: vent_row_decoder(),
  )
}

/// Generated from src/albedo_ext_paperclips/ledger/sql/page.sql
pub fn page(
  db db: sqlight.Connection,
  before before: Int,
  limit limit: Int,
) -> Result(List(VentRow), String) {
  albedo_sqlite.rows(
    "SELECT id,title,topic,message,suggestion,reply,status,session,cwd,created_at,resolution,resolved_by,revision,updated_at FROM paperclips WHERE id<@before ORDER BY id DESC LIMIT @limit",
    on: db,
    with: [sqlight.int(before), sqlight.int(limit)],
    expecting: vent_row_decoder(),
  )
}

/// Generated from src/albedo_ext_paperclips/ledger/sql/resolve.sql
pub fn resolve(
  db db: sqlight.Connection,
  resolution resolution: String,
  session session: Option(String),
  id id: Int,
) -> Result(List(VentRow), String) {
  albedo_sqlite.rows(
    "UPDATE paperclips SET status='resolved',resolution=@resolution,resolved_by=@session,revision=revision+1,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE id=@id AND status IN ('open','acknowledged') RETURNING id,title,topic,message,suggestion,reply,status,session,cwd,created_at,resolution,resolved_by,revision,updated_at",
    on: db,
    with: [
      sqlight.text(resolution),
      sqlight.nullable(sqlight.text, session),
      sqlight.int(id),
    ],
    expecting: vent_row_decoder(),
  )
}

/// Generated from src/albedo_ext_paperclips/ledger/sql/update_at_revision.sql
pub fn update_at_revision(
  db db: sqlight.Connection,
  status status: String,
  reply reply: String,
  resolution resolution: String,
  id id: Int,
  revision revision: Int,
) -> Result(List(VentRow), String) {
  albedo_sqlite.rows(
    "UPDATE paperclips SET status=@status,reply=@reply,resolution=@resolution,revision=revision+1,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE id=@id AND revision=@revision RETURNING id,title,topic,message,suggestion,reply,status,session,cwd,created_at,resolution,resolved_by,revision,updated_at",
    on: db,
    with: [
      sqlight.text(status),
      sqlight.text(reply),
      sqlight.text(resolution),
      sqlight.int(id),
      sqlight.int(revision),
    ],
    expecting: vent_row_decoder(),
  )
}
