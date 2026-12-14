import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_mcp/resources/sql/insert.sql
///   src/albedo_ext_mcp/resources/sql/list.sql
pub type ResourceRow {
  ResourceRow(
    session: String,
    server: String,
    uri: String,
    status: String,
    detail: Option(String),
    created_at: Int,
  )
}

/// Shared return type for queries in this directory:
///   src/albedo_ext_mcp/resources/sql/rows.sql
pub type WatchRow {
  WatchRow(session: String, server: String, uri: String)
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
  decode.success(ResourceRow(
    session:,
    server:,
    uri:,
    status:,
    detail:,
    created_at:,
  ))
}

fn watch_row_decoder() -> decode.Decoder(WatchRow) {
  use session <- decode.field(0, decode.string)
  use server <- decode.field(1, decode.string)
  use uri <- decode.field(2, decode.string)
  decode.success(WatchRow(session:, server:, uri:))
}

fn watcher_row_decoder() -> decode.Decoder(WatcherRow) {
  use session <- decode.field(0, decode.string)
  use uri <- decode.field(1, decode.string)
  decode.success(WatcherRow(session:, uri:))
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
  session session: String,
  server server: String,
  uri uri: String,
  created_at created_at: Int,
  overall overall: Int,
) -> Result(List(ResourceRow), String) {
  albedo_sqlite.rows(
    "INSERT INTO mcp_resource_subscriptions(session,server,uri,status,detail,created_at) SELECT @session,@server,@uri,coalesce(watched.status,'connecting'),watched.detail,@created_at FROM (SELECT 1) LEFT JOIN (SELECT status,detail FROM mcp_resource_subscriptions WHERE server=@server AND uri=@uri LIMIT 1) AS watched WHERE (SELECT count(*) FROM mcp_resource_subscriptions) < @overall RETURNING session AS session,server AS server,uri AS uri,status AS status,detail,created_at AS created_at",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(uri),
      sqlight.int(created_at),
      sqlight.int(overall),
    ],
    expecting: resource_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/resources/sql/list.sql
pub fn list(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(ResourceRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session,server AS server,uri AS uri,status AS status,detail,created_at AS created_at FROM mcp_resource_subscriptions WHERE session=@session ORDER BY server,uri LIMIT 64",
    on: db,
    with: [sqlight.text(session)],
    expecting: resource_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/resources/sql/remove_session.sql
pub fn remove_session(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "DELETE FROM mcp_resource_subscriptions WHERE session=@session RETURNING uri",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/resources/sql/report.sql
pub fn report(
  db db: sqlight.Connection,
  status status: String,
  detail detail: Option(String),
  server server: String,
  uri uri: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE mcp_resource_subscriptions SET status=@status,detail=@detail WHERE server=@server AND uri=@uri AND (status<>@status OR detail IS NOT @detail) RETURNING uri",
    on: db,
    with: [
      sqlight.text(status),
      sqlight.nullable(sqlight.text, detail),
      sqlight.text(server),
      sqlight.text(uri),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/resources/sql/rows.sql
pub fn rows(db db: sqlight.Connection) -> Result(List(WatchRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session,server AS server,uri AS uri FROM mcp_resource_subscriptions ORDER BY server,uri,session LIMIT 4096",
    on: db,
    with: [],
    expecting: watch_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/resources/sql/unsubscribe.sql
pub fn unsubscribe(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  uri uri: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "DELETE FROM mcp_resource_subscriptions WHERE session=@session AND server=@server AND uri=@uri RETURNING uri",
    on: db,
    with: [sqlight.text(session), sqlight.text(server), sqlight.text(uri)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/resources/sql/watchers.sql
pub fn watchers(
  db db: sqlight.Connection,
  server server: String,
) -> Result(List(WatcherRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session,uri AS uri FROM mcp_resource_subscriptions WHERE server=@server ORDER BY session,uri LIMIT 4096",
    on: db,
    with: [sqlight.text(server)],
    expecting: watcher_row_decoder(),
  )
}
