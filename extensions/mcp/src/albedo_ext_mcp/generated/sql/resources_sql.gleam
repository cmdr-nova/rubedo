import albedo_sqlite
import albedo_sqlite/identifier
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_mcp/resources/sql/held.sql
///   src/albedo_ext_mcp/resources/sql/list.sql
pub type ResourceRow {
  ResourceRow(
    session: String,
    server: String,
    uri: String,
    status: String,
    detail: Option(String),
    created_at: Int,
    source: String,
  )
}

/// Shared return type for queries in this directory:
///   src/albedo_ext_mcp/resources/sql/rows.sql
pub type WatchRow {
  WatchRow(session: String, source: String, server: String, uri: String)
}

/// Shared return type for queries in this directory:
///   src/albedo_ext_mcp/resources/sql/watchers.sql
pub type WatcherRow {
  WatcherRow(session: String, uri: String)
}

fn resource_row_decoder() -> decode.Decoder(ResourceRow) {
  use session <- decode.field(0, decode.string)
  use server <- decode.field(1, decode.string)
  use uri <- decode.field(2, decode.string)
  use status <- decode.field(3, decode.string)
  use detail <- decode.field(4, decode.optional(decode.string))
  use created_at <- decode.field(5, decode.int)
  use source <- decode.field(6, decode.string)
  decode.success(ResourceRow(
    session:,
    server:,
    uri:,
    status:,
    detail:,
    created_at:,
    source:,
  ))
}

fn watch_row_decoder() -> decode.Decoder(WatchRow) {
  use session <- decode.field(0, decode.string)
  use source <- decode.field(1, decode.string)
  use server <- decode.field(2, decode.string)
  use uri <- decode.field(3, decode.string)
  decode.success(WatchRow(session:, source:, server:, uri:))
}

fn watcher_row_decoder() -> decode.Decoder(WatcherRow) {
  use session <- decode.field(0, decode.string)
  use uri <- decode.field(1, decode.string)
  decode.success(WatcherRow(session:, uri:))
}

/// Generated from src/albedo_ext_mcp/resources/sql/held.sql
pub fn held(
  db db: sqlight.Connection,
  session session: String,
  source source: String,
  server server: String,
  uri uri: String,
) -> Result(List(ResourceRow), String) {
  albedo_sqlite.rows(
    "SELECT session,server,uri,status,detail,created_at,source FROM ( SELECT 'configured' AS source,session,server,uri,status,detail,created_at FROM mcp_resource_subscriptions UNION ALL SELECT 'editor' AS source,session,server,uri,status,detail,created_at FROM mcp_editor_resource_subscriptions ) AS subscriptions WHERE session=@session AND source=@source AND server=@server AND uri=@uri",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(source),
      sqlight.text(server),
      sqlight.text(uri),
    ],
    expecting: resource_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/resources/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_mcp/resources/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS mcp_resource_subscriptions (\n session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n server TEXT NOT NULL,\n uri TEXT NOT NULL,\n status TEXT NOT NULL DEFAULT 'connecting' CHECK(status IN ('connecting','listening','unavailable')),\n detail TEXT,\n created_at INTEGER NOT NULL,\n PRIMARY KEY(session, server, uri)\n) WITHOUT ROWID;\nCREATE INDEX IF NOT EXISTS mcp_resource_subscriptions_server ON mcp_resource_subscriptions(server, uri);\nCREATE TRIGGER IF NOT EXISTS mcp_resource_subscriptions_capacity\nBEFORE INSERT ON mcp_resource_subscriptions\nWHEN (SELECT count(*) FROM mcp_resource_subscriptions) >= 4096\n  OR (SELECT count(*) FROM mcp_resource_subscriptions WHERE session=NEW.session) >= 64\nBEGIN\n SELECT RAISE(ABORT, 'MCP resource subscription capacity exceeded');\nEND;\nCREATE TABLE IF NOT EXISTS mcp_editor_resource_subscriptions (\n session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n server TEXT NOT NULL,\n uri TEXT NOT NULL,\n status TEXT NOT NULL DEFAULT 'connecting' CHECK(status IN ('connecting','listening','unavailable')),\n detail TEXT,\n created_at INTEGER NOT NULL,\n PRIMARY KEY(session, server, uri)\n) WITHOUT ROWID;\nCREATE TRIGGER IF NOT EXISTS mcp_editor_resource_subscriptions_capacity\nBEFORE INSERT ON mcp_editor_resource_subscriptions\nWHEN (SELECT count(*) FROM mcp_resource_subscriptions) + (SELECT count(*) FROM mcp_editor_resource_subscriptions) >= 4096\n  OR (SELECT count(*) FROM mcp_resource_subscriptions WHERE session=NEW.session) + (SELECT count(*) FROM mcp_editor_resource_subscriptions WHERE session=NEW.session) >= 64\nBEGIN\n SELECT RAISE(ABORT, 'MCP resource subscription capacity exceeded');\nEND;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_mcp/resources/sql/insert.sql
pub fn insert(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  session session: String,
  server server: String,
  uri uri: String,
  created_at created_at: Int,
  source source: String,
  overall overall: Int,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "INSERT INTO "
      <> identifier.sql(table)
      <> " (session,server,uri,status,detail,created_at) SELECT @session,@server,@uri,coalesce(watched.status,'connecting'),watched.detail,@created_at FROM (SELECT 1) LEFT JOIN (SELECT status,detail FROM ( SELECT 'configured' AS source,session,server,uri,status,detail,created_at FROM mcp_resource_subscriptions UNION ALL SELECT 'editor' AS source,session,server,uri,status,detail,created_at FROM mcp_editor_resource_subscriptions ) AS subscriptions WHERE source=@source AND server=@server AND uri=@uri AND (@source='configured' OR session=@session) LIMIT 1) AS watched WHERE (SELECT count(*) FROM ( SELECT 'configured' AS source,session,server,uri,status,detail,created_at FROM mcp_resource_subscriptions UNION ALL SELECT 'editor' AS source,session,server,uri,status,detail,created_at FROM mcp_editor_resource_subscriptions ) AS subscriptions) < @overall RETURNING uri",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(uri),
      sqlight.int(created_at),
      sqlight.text(source),
      sqlight.int(overall),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/resources/sql/list.sql
pub fn list(
  db db: sqlight.Connection,
  session session: String,
  source source: String,
) -> Result(List(ResourceRow), String) {
  albedo_sqlite.rows(
    "SELECT session,server,uri,status,detail,created_at,source FROM ( SELECT 'configured' AS source,session,server,uri,status,detail,created_at FROM mcp_resource_subscriptions UNION ALL SELECT 'editor' AS source,session,server,uri,status,detail,created_at FROM mcp_editor_resource_subscriptions ) AS subscriptions WHERE session=@session AND source=@source ORDER BY server,uri LIMIT 64",
    on: db,
    with: [sqlight.text(session), sqlight.text(source)],
    expecting: resource_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/resources/sql/remove_session.sql
pub fn remove_session(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "DELETE FROM "
      <> identifier.sql(table)
      <> " WHERE session=@session RETURNING uri",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/resources/sql/report.sql
pub fn report(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  status status: String,
  detail detail: Option(String),
  server server: String,
  uri uri: String,
  session session: Option(String),
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE "
      <> identifier.sql(table)
      <> " SET status=@status,detail=@detail WHERE server=@server AND uri=@uri AND (@session IS NULL OR session=@session) AND (status<>@status OR detail IS NOT @detail) RETURNING uri",
    on: db,
    with: [
      sqlight.text(status),
      sqlight.nullable(sqlight.text, detail),
      sqlight.text(server),
      sqlight.text(uri),
      sqlight.nullable(sqlight.text, session),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/resources/sql/rows.sql
pub fn rows(db db: sqlight.Connection) -> Result(List(WatchRow), String) {
  albedo_sqlite.rows(
    "SELECT session,source,server,uri FROM ( SELECT 'configured' AS source,session,server,uri,status,detail,created_at FROM mcp_resource_subscriptions UNION ALL SELECT 'editor' AS source,session,server,uri,status,detail,created_at FROM mcp_editor_resource_subscriptions ) AS subscriptions ORDER BY source,server,uri,session LIMIT 4096",
    on: db,
    with: [],
    expecting: watch_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/resources/sql/unsubscribe.sql
pub fn unsubscribe(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  session session: String,
  server server: String,
  uri uri: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "DELETE FROM "
      <> identifier.sql(table)
      <> " WHERE session=@session AND server=@server AND uri=@uri RETURNING uri",
    on: db,
    with: [sqlight.text(session), sqlight.text(server), sqlight.text(uri)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/resources/sql/watchers.sql
pub fn watchers(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  server server: String,
  session session: Option(String),
) -> Result(List(WatcherRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session,uri AS uri FROM "
      <> identifier.sql(table)
      <> " WHERE server=@server AND (@session IS NULL OR session=@session) ORDER BY session,uri LIMIT 4096",
    on: db,
    with: [sqlight.text(server), sqlight.nullable(sqlight.text, session)],
    expecting: watcher_row_decoder(),
  )
}
