import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_discord/bots/sql/armed_bots.sql
///   src/albedo_ext_discord/bots/sql/find.sql
///   src/albedo_ext_discord/bots/sql/for_session.sql
pub type BotRow {
  BotRow(
    id: String,
    session: String,
    name: String,
    owner_id: String,
    enabled: Int,
    application_id: Option(String),
    user_id: Option(String),
    username: Option(String),
    revision: Int,
    token: String,
    token_ref: Option(String),
  )
}

/// Shared return type for queries in this directory:
///   src/albedo_ext_discord/bots/sql/list_all.sql
///   src/albedo_ext_discord/bots/sql/overview.sql
pub type OverviewRow {
  OverviewRow(
    id: String,
    session: String,
    name: String,
    owner_id: String,
    enabled: Int,
    application_id: Option(String),
    user_id: Option(String),
    username: Option(String),
    revision: Int,
    token: String,
    token_ref: Option(String),
    channels: Int,
    allowed: Int,
    requests: Int,
  )
}

fn bot_row_decoder() -> decode.Decoder(BotRow) {
  use id <- decode.field(0, decode.string)
  use session <- decode.field(1, decode.string)
  use name <- decode.field(2, decode.string)
  use owner_id <- decode.field(3, decode.string)
  use enabled <- decode.field(4, decode.int)
  use application_id <- decode.field(5, decode.optional(decode.string))
  use user_id <- decode.field(6, decode.optional(decode.string))
  use username <- decode.field(7, decode.optional(decode.string))
  use revision <- decode.field(8, decode.int)
  use token <- decode.field(9, decode.string)
  use token_ref <- decode.field(10, decode.optional(decode.string))
  decode.success(BotRow(
    id:,
    session:,
    name:,
    owner_id:,
    enabled:,
    application_id:,
    user_id:,
    username:,
    revision:,
    token:,
    token_ref:,
  ))
}

fn overview_row_decoder() -> decode.Decoder(OverviewRow) {
  use id <- decode.field(0, decode.string)
  use session <- decode.field(1, decode.string)
  use name <- decode.field(2, decode.string)
  use owner_id <- decode.field(3, decode.string)
  use enabled <- decode.field(4, decode.int)
  use application_id <- decode.field(5, decode.optional(decode.string))
  use user_id <- decode.field(6, decode.optional(decode.string))
  use username <- decode.field(7, decode.optional(decode.string))
  use revision <- decode.field(8, decode.int)
  use token <- decode.field(9, decode.string)
  use token_ref <- decode.field(10, decode.optional(decode.string))
  use channels <- decode.field(11, decode.int)
  use allowed <- decode.field(12, decode.int)
  use requests <- decode.field(13, decode.int)
  decode.success(OverviewRow(
    id:,
    session:,
    name:,
    owner_id:,
    enabled:,
    application_id:,
    user_id:,
    username:,
    revision:,
    token:,
    token_ref:,
    channels:,
    allowed:,
    requests:,
  ))
}

/// Generated from src/albedo_ext_discord/bots/sql/armed_bots.sql
pub fn armed_bots(
  db db: sqlight.Connection,
  sessions sessions: String,
) -> Result(List(BotRow), String) {
  albedo_sqlite.rows(
    "SELECT b.id AS id,b.session AS session,b.name,b.owner_id,b.enabled,b.application_id,b.user_id,b.username,b.revision,b.token,b.token_ref FROM discord_bots b WHERE b.enabled=1 AND b.session IN (SELECT value FROM json_each(@sessions)) ORDER BY b.name",
    on: db,
    with: [sqlight.text(sessions)],
    expecting: bot_row_decoder(),
  )
}

/// Generated from src/albedo_ext_discord/bots/sql/find.sql
pub fn find(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(BotRow), String) {
  albedo_sqlite.rows(
    "SELECT b.id AS id,b.session AS session,b.name,b.owner_id,b.enabled,b.application_id,b.user_id,b.username,b.revision,b.token,b.token_ref FROM discord_bots b WHERE b.id=@id",
    on: db,
    with: [sqlight.text(id)],
    expecting: bot_row_decoder(),
  )
}

/// Generated from src/albedo_ext_discord/bots/sql/for_session.sql
pub fn for_session(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(BotRow), String) {
  albedo_sqlite.rows(
    "SELECT b.id AS id,b.session AS session,b.name,b.owner_id,b.enabled,b.application_id,b.user_id,b.username,b.revision,b.token,b.token_ref FROM discord_bots b WHERE b.session=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: bot_row_decoder(),
  )
}

/// Generated from src/albedo_ext_discord/bots/sql/list_all.sql
pub fn list_all(
  db db: sqlight.Connection,
) -> Result(List(OverviewRow), String) {
  albedo_sqlite.rows(
    "SELECT b.id AS id,b.session AS session,b.name,b.owner_id,b.enabled,b.application_id,b.user_id,b.username,b.revision,b.token,b.token_ref ,CAST((SELECT count(*) FROM discord_channels c WHERE c.bot=b.id) AS INTEGER) AS channels, CAST((SELECT count(*) FROM discord_allowed a WHERE a.bot=b.id) AS INTEGER) AS allowed, CAST((SELECT count(*) FROM discord_requests r WHERE r.bot=b.id) AS INTEGER) AS requests FROM discord_bots b ORDER BY b.session,b.name",
    on: db,
    with: [],
    expecting: overview_row_decoder(),
  )
}

/// Generated from src/albedo_ext_discord/bots/sql/overview.sql
pub fn overview(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(OverviewRow), String) {
  albedo_sqlite.rows(
    "SELECT b.id AS id,b.session AS session,b.name,b.owner_id,b.enabled,b.application_id,b.user_id,b.username,b.revision,b.token,b.token_ref ,CAST((SELECT count(*) FROM discord_channels c WHERE c.bot=b.id) AS INTEGER) AS channels, CAST((SELECT count(*) FROM discord_allowed a WHERE a.bot=b.id) AS INTEGER) AS allowed, CAST((SELECT count(*) FROM discord_requests r WHERE r.bot=b.id) AS INTEGER) AS requests FROM discord_bots b WHERE b.id=@id",
    on: db,
    with: [sqlight.text(id)],
    expecting: overview_row_decoder(),
  )
}
