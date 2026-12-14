import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_mcp/channels/sql/held.sql
///   src/albedo_ext_mcp/channels/sql/insert.sql
///   src/albedo_ext_mcp/channels/sql/list.sql
pub type ChannelRow {
  ChannelRow(
    session: String,
    server: String,
    status: String,
    detail: Option(String),
    created_at: Int,
  )
}

/// Shared return type for queries in this directory:
///   src/albedo_ext_mcp/channels/sql/pairs.sql
pub type PairRow {
  PairRow(session: String, server: String)
}

fn channel_row_decoder() -> decode.Decoder(ChannelRow) {
  use session <- decode.field(0, decode.string)
  use server <- decode.field(1, decode.string)
  use status <- decode.field(2, decode.string)
  use detail <- decode.field(3, decode.optional(decode.string))
  use created_at <- decode.field(4, decode.int)
  decode.success(ChannelRow(session:, server:, status:, detail:, created_at:))
}

fn pair_row_decoder() -> decode.Decoder(PairRow) {
  use session <- decode.field(0, decode.string)
  use server <- decode.field(1, decode.string)
  decode.success(PairRow(session:, server:))
}

/// Generated from src/albedo_ext_mcp/channels/sql/held.sql
pub fn held(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
) -> Result(List(ChannelRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session,server AS server,status AS status,detail,created_at AS created_at FROM mcp_channel_subscriptions WHERE session=@session AND server=@server",
    on: db,
    with: [sqlight.text(session), sqlight.text(server)],
    expecting: channel_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/channels/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_mcp/channels/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS mcp_channel_subscriptions (\n session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n server TEXT NOT NULL,\n status TEXT NOT NULL DEFAULT 'connecting' CHECK(status IN ('connecting','listening','unavailable')),\n detail TEXT,\n created_at INTEGER NOT NULL,\n PRIMARY KEY(session, server)\n) WITHOUT ROWID;\nCREATE TABLE IF NOT EXISTS mcp_editor_channel_subscriptions (\n session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n server TEXT NOT NULL,\n status TEXT NOT NULL DEFAULT 'connecting' CHECK(status IN ('connecting','listening','unavailable')),\n detail TEXT,\n created_at INTEGER NOT NULL,\n PRIMARY KEY(session, server)\n) WITHOUT ROWID;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_mcp/channels/sql/insert.sql
pub fn insert(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  created_at created_at: Int,
) -> Result(List(ChannelRow), String) {
  albedo_sqlite.rows(
    "INSERT INTO mcp_channel_subscriptions(session,server,created_at) VALUES(@session,@server,@created_at) RETURNING session AS session,server AS server,status AS status,detail,created_at AS created_at",
    on: db,
    with: [sqlight.text(session), sqlight.text(server), sqlight.int(created_at)],
    expecting: channel_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/channels/sql/list.sql
pub fn list(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(ChannelRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session,server AS server,status AS status,detail,created_at AS created_at FROM mcp_channel_subscriptions WHERE session=@session ORDER BY server LIMIT 64",
    on: db,
    with: [sqlight.text(session)],
    expecting: channel_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/channels/sql/pairs.sql
pub fn pairs(db db: sqlight.Connection) -> Result(List(PairRow), String) {
  albedo_sqlite.rows(
    "SELECT session AS session,server AS server FROM mcp_channel_subscriptions ORDER BY session,server LIMIT 4096",
    on: db,
    with: [],
    expecting: pair_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/channels/sql/remove_session.sql
pub fn remove_session(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "DELETE FROM mcp_channel_subscriptions WHERE session=@session RETURNING server",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/channels/sql/report.sql
pub fn report(
  db db: sqlight.Connection,
  status status: String,
  detail detail: Option(String),
  session session: String,
  server server: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE mcp_channel_subscriptions SET status=@status,detail=@detail WHERE session=@session AND server=@server AND (status<>@status OR detail IS NOT @detail) RETURNING server",
    on: db,
    with: [
      sqlight.text(status),
      sqlight.nullable(sqlight.text, detail),
      sqlight.text(session),
      sqlight.text(server),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/channels/sql/unsubscribe.sql
pub fn unsubscribe(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "DELETE FROM mcp_channel_subscriptions WHERE session=@session AND server=@server RETURNING server",
    on: db,
    with: [sqlight.text(session), sqlight.text(server)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}
