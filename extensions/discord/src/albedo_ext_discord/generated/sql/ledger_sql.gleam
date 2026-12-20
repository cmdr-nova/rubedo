import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_discord/ledger/sql/people.sql
pub type PersonRow {
  PersonRow(
    user_id: String,
    name: Option(String),
    added_at: Int,
    dm: Int,
    instructions: Int,
  )
}

fn person_row_decoder() -> decode.Decoder(PersonRow) {
  use user_id <- decode.field(0, decode.string)
  use name <- decode.field(1, decode.optional(decode.string))
  use added_at <- decode.field(2, decode.int)
  use dm <- decode.field(3, decode.int)
  use instructions <- decode.field(4, decode.int)
  decode.success(PersonRow(user_id:, name:, added_at:, dm:, instructions:))
}

/// Generated from src/albedo_ext_discord/ledger/sql/add_token_ref.sql
pub fn add_token_ref(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_ext_discord/ledger/sql/add_token_ref.sql",
      #("discord_bots", [
        #("token_ref", "ALTER TABLE discord_bots ADD COLUMN token_ref TEXT;"),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo_ext_discord/ledger/sql/advance_existing_cursor.sql
pub fn advance_existing_cursor(
  db db: sqlight.Connection,
  message message: String,
  bot bot: String,
  channel channel: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE discord_cursors SET last_seen=@message WHERE bot=@bot AND channel_id=@channel AND (length(@message)>length(last_seen) OR (length(@message)=length(last_seen) AND @message COLLATE BINARY>last_seen))",
    on: db,
    with: [sqlight.text(message), sqlight.text(bot), sqlight.text(channel)],
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/armed.sql
pub fn armed(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT coalesce(channel_name,channel_id) AS channel FROM discord_channels WHERE bot=@id ORDER BY 1",
    on: db,
    with: [sqlight.text(id)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/bump_revision.sql
pub fn bump_revision(
  db db: sqlight.Connection,
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE discord_bots SET revision=revision+1 WHERE id=@id",
    on: db,
    with: [sqlight.text(id)],
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/count_session_bots.sql
pub fn count_session_bots(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(count(*) AS INTEGER) AS total FROM discord_bots WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/cursors.sql
pub type CursorsRow {
  CursorsRow(channel_id: String, last_seen: String)
}

/// Generated from src/albedo_ext_discord/ledger/sql/cursors.sql
pub fn cursors(
  db db: sqlight.Connection,
  bot bot: String,
) -> Result(List(CursorsRow), String) {
  albedo_sqlite.rows(
    "SELECT channel_id,last_seen FROM discord_cursors WHERE bot=@bot ORDER BY channel_id",
    on: db,
    with: [sqlight.text(bot)],
    expecting: {
      use channel_id <- decode.field(0, decode.string)
      use last_seen <- decode.field(1, decode.string)
      decode.success(CursorsRow(channel_id:, last_seen:))
    },
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/delete.sql
pub fn delete(db db: sqlight.Connection, id id: String) -> Result(Nil, String) {
  albedo_sqlite.run("DELETE FROM discord_bots WHERE id=@id", on: db, with: [
    sqlight.text(id),
  ])
}

/// Generated from src/albedo_ext_discord/ledger/sql/delete_channel.sql
pub fn delete_channel(
  db db: sqlight.Connection,
  bot bot: String,
  channel_id channel_id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM discord_channels WHERE bot=@bot AND channel_id=@channel_id",
    on: db,
    with: [sqlight.text(bot), sqlight.text(channel_id)],
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/disallow.sql
pub fn disallow(
  db db: sqlight.Connection,
  bot bot: String,
  user_id user_id: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "DELETE FROM discord_allowed WHERE bot=@bot AND user_id=@user_id RETURNING user_id",
    on: db,
    with: [sqlight.text(bot), sqlight.text(user_id)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/dismiss.sql
pub fn dismiss(
  db db: sqlight.Connection,
  bot bot: String,
  user_id user_id: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "DELETE FROM discord_requests WHERE bot=@bot AND user_id=@user_id RETURNING user_id",
    on: db,
    with: [sqlight.text(bot), sqlight.text(user_id)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_discord/ledger/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS discord_bots (\n id TEXT PRIMARY KEY,\n session TEXT NOT NULL UNIQUE REFERENCES sessions(id) ON DELETE CASCADE,\n name TEXT NOT NULL,\n token TEXT NOT NULL,\n owner_id TEXT NOT NULL,\n enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0,1)),\n application_id TEXT,\n user_id TEXT,\n username TEXT,\n revision INTEGER NOT NULL DEFAULT 1,\n created_at INTEGER\n);\nCREATE TABLE IF NOT EXISTS discord_channels (\n bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,\n channel_id TEXT NOT NULL,\n guild_id TEXT,\n guild_name TEXT,\n channel_name TEXT,\n delivery TEXT NOT NULL CHECK(delivery IN ('turn','tool')),\n mentions_only INTEGER NOT NULL DEFAULT 0 CHECK(mentions_only IN (0,1)),\n PRIMARY KEY(bot,channel_id)\n);\nCREATE TABLE IF NOT EXISTS discord_allowed (\n bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,\n user_id TEXT NOT NULL,\n name TEXT,\n added_at INTEGER NOT NULL,\n PRIMARY KEY(bot,user_id)\n);\nCREATE TABLE IF NOT EXISTS discord_instructors (\n bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,\n user_id TEXT NOT NULL,\n name TEXT,\n added_at INTEGER NOT NULL,\n PRIMARY KEY(bot,user_id)\n);\nCREATE TABLE IF NOT EXISTS discord_requests (\n bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,\n user_id TEXT NOT NULL,\n username TEXT NOT NULL,\n preview TEXT NOT NULL,\n last_at INTEGER NOT NULL,\n count INTEGER NOT NULL DEFAULT 1,\n PRIMARY KEY(bot,user_id)\n);\nCREATE TABLE IF NOT EXISTS discord_cursors (\n bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,\n channel_id TEXT NOT NULL,\n last_seen TEXT NOT NULL,\n PRIMARY KEY(bot,channel_id)\n);\nCREATE TABLE IF NOT EXISTS discord_question_cards (\n set_id TEXT PRIMARY KEY NOT NULL,\n bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,\n channel_id TEXT NOT NULL,\n message_id TEXT NOT NULL,\n draft TEXT NOT NULL DEFAULT '{}',\n open INTEGER NOT NULL DEFAULT 1 CHECK(open IN (0,1))\n);\nCREATE INDEX IF NOT EXISTS discord_question_cards_bot ON discord_question_cards(bot, open);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/insert_bot.sql
pub fn insert_bot(
  db db: sqlight.Connection,
  id id: Option(String),
  session session: String,
  name name: String,
  token token: String,
  token_ref token_ref: Option(String),
  owner_id owner_id: String,
  created_at created_at: Option(Int),
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO discord_bots(id,session,name,token,token_ref,owner_id,created_at) VALUES(@id,@session,@name,@token,@token_ref,@owner_id,@created_at)",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, id),
      sqlight.text(session),
      sqlight.text(name),
      sqlight.text(token),
      sqlight.nullable(sqlight.text, token_ref),
      sqlight.text(owner_id),
      sqlight.nullable(sqlight.int, created_at),
    ],
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/instructs.sql
pub fn instructs(
  db db: sqlight.Connection,
  bot bot: String,
  user_id user_id: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(1 AS INTEGER) AS present FROM discord_instructors WHERE bot=@bot AND user_id=@user_id",
    on: db,
    with: [sqlight.text(bot), sqlight.text(user_id)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/people.sql
pub fn people(
  db db: sqlight.Connection,
  bot bot: String,
) -> Result(List(PersonRow), String) {
  albedo_sqlite.rows(
    "SELECT user_id,max(name) AS name,min(added_at) AS added_at,max(dm) AS dm,max(instructions) AS instructions FROM ( SELECT user_id,name,added_at,1 AS dm,0 AS instructions FROM discord_allowed WHERE bot=@bot UNION ALL SELECT user_id,name,added_at,0 AS dm,1 AS instructions FROM discord_instructors WHERE bot=@bot ) GROUP BY user_id ORDER BY min(added_at),user_id",
    on: db,
    with: [sqlight.text(bot)],
    expecting: person_row_decoder(),
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/prune_access_requests.sql
pub fn prune_access_requests(
  db db: sqlight.Connection,
  bot bot: String,
  request_limit request_limit: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM discord_requests WHERE bot=@bot AND user_id NOT IN (SELECT user_id FROM discord_requests WHERE bot=@bot ORDER BY last_at DESC,user_id LIMIT @request_limit)",
    on: db,
    with: [sqlight.text(bot), sqlight.int(request_limit)],
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/record_identity.sql
pub fn record_identity(
  db db: sqlight.Connection,
  user_id user_id: Option(String),
  username username: Option(String),
  application_id application_id: Option(String),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE discord_bots SET user_id=@user_id,username=@username,application_id=COALESCE(@application_id,application_id) WHERE id=@id",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, user_id),
      sqlight.nullable(sqlight.text, username),
      sqlight.nullable(sqlight.text, application_id),
      sqlight.text(id),
    ],
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/requests.sql
pub type RequestsRow {
  RequestsRow(
    user_id: String,
    username: String,
    preview: String,
    last_at: Int,
    count: Int,
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/requests.sql
pub fn requests(
  db db: sqlight.Connection,
  bot bot: String,
) -> Result(List(RequestsRow), String) {
  albedo_sqlite.rows(
    "SELECT user_id,username,preview,last_at,count FROM discord_requests WHERE bot=@bot ORDER BY last_at DESC,user_id",
    on: db,
    with: [sqlight.text(bot)],
    expecting: {
      use user_id <- decode.field(0, decode.string)
      use username <- decode.field(1, decode.string)
      use preview <- decode.field(2, decode.string)
      use last_at <- decode.field(3, decode.int)
      use count <- decode.field(4, decode.int)
      decode.success(RequestsRow(
        user_id:,
        username:,
        preview:,
        last_at:,
        count:,
      ))
    },
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/retire.sql
pub fn retire(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE discord_bots SET enabled=0,revision=revision+1 WHERE session=@session AND enabled=1 RETURNING name",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/runnable.sql
pub type RunnableRow {
  RunnableRow(
    session: String,
    id: String,
    token: String,
    token_ref: Option(String),
    enabled: Int,
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/runnable.sql
pub fn runnable(
  db db: sqlight.Connection,
) -> Result(List(RunnableRow), String) {
  albedo_sqlite.rows(
    "SELECT session,id AS id,token,token_ref,enabled FROM discord_bots",
    on: db,
    with: [],
    expecting: {
      use session <- decode.field(0, decode.string)
      use id <- decode.field(1, decode.string)
      use token <- decode.field(2, decode.string)
      use token_ref <- decode.field(3, decode.optional(decode.string))
      use enabled <- decode.field(4, decode.int)
      decode.success(RunnableRow(session:, id:, token:, token_ref:, enabled:))
    },
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/token_refs.sql
pub type TokenRefsRow {
  TokenRefsRow(id: String, token: String, token_ref: Option(String))
}

/// Generated from src/albedo_ext_discord/ledger/sql/token_refs.sql
pub fn token_refs(
  db db: sqlight.Connection,
) -> Result(List(TokenRefsRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id,token,token_ref FROM discord_bots",
    on: db,
    with: [],
    expecting: {
      use id <- decode.field(0, decode.string)
      use token <- decode.field(1, decode.string)
      use token_ref <- decode.field(2, decode.optional(decode.string))
      decode.success(TokenRefsRow(id:, token:, token_ref:))
    },
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/unlist_instructor.sql
pub fn unlist_instructor(
  db db: sqlight.Connection,
  bot bot: String,
  user_id user_id: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "DELETE FROM discord_instructors WHERE bot=@bot AND user_id=@user_id RETURNING user_id",
    on: db,
    with: [sqlight.text(bot), sqlight.text(user_id)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/update_bot.sql
pub fn update_bot(
  db db: sqlight.Connection,
  name name: Option(String),
  token token: Option(String),
  token_ref token_ref: Option(String),
  owner_id owner_id: Option(String),
  enabled enabled: Option(Int),
  id id: String,
  revision revision: Int,
) -> Result(List(Option(String)), String) {
  albedo_sqlite.rows(
    "UPDATE discord_bots SET name=coalesce(@name,name), token=coalesce(@token,token), token_ref=coalesce(@token_ref,token_ref), owner_id=coalesce(@owner_id,owner_id), enabled=coalesce(@enabled,enabled), revision=revision+1, application_id=CASE WHEN @token IS NULL THEN application_id END, user_id=CASE WHEN @token IS NULL THEN user_id END, username=CASE WHEN @token IS NULL THEN username END WHERE id=@id AND revision=@revision RETURNING id",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, name),
      sqlight.nullable(sqlight.text, token),
      sqlight.nullable(sqlight.text, token_ref),
      sqlight.nullable(sqlight.text, owner_id),
      sqlight.nullable(sqlight.int, enabled),
      sqlight.text(id),
      sqlight.int(revision),
    ],
    expecting: decode.field(0, decode.optional(decode.string), decode.success),
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/upsert_access_request.sql
pub fn upsert_access_request(
  db db: sqlight.Connection,
  bot bot: String,
  user_id user_id: String,
  username username: String,
  preview preview: String,
  last_at last_at: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO discord_requests(bot,user_id,username,preview,last_at,count) VALUES(@bot,@user_id,@username,@preview,@last_at,1) ON CONFLICT(bot,user_id) DO UPDATE SET username=excluded.username,preview=excluded.preview,last_at=excluded.last_at,count=count+1",
    on: db,
    with: [
      sqlight.text(bot),
      sqlight.text(user_id),
      sqlight.text(username),
      sqlight.text(preview),
      sqlight.int(last_at),
    ],
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/upsert_allowed_user.sql
pub fn upsert_allowed_user(
  db db: sqlight.Connection,
  bot bot: String,
  user_id user_id: String,
  name name: Option(String),
  added_at added_at: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO discord_allowed(bot,user_id,name,added_at) VALUES(@bot,@user_id,@name,@added_at) ON CONFLICT(bot,user_id) DO UPDATE SET name=COALESCE(excluded.name,name)",
    on: db,
    with: [
      sqlight.text(bot),
      sqlight.text(user_id),
      sqlight.nullable(sqlight.text, name),
      sqlight.int(added_at),
    ],
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/upsert_channel.sql
pub fn upsert_channel(
  db db: sqlight.Connection,
  bot bot: String,
  channel_id channel_id: String,
  guild_id guild_id: Option(String),
  guild_name guild_name: Option(String),
  channel_name channel_name: Option(String),
  delivery delivery: String,
  mentions_only mentions_only: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO discord_channels(bot,channel_id,guild_id,guild_name,channel_name,delivery,mentions_only) VALUES(@bot,@channel_id,@guild_id,@guild_name,@channel_name,@delivery,@mentions_only) ON CONFLICT(bot,channel_id) DO UPDATE SET guild_id=COALESCE(excluded.guild_id,guild_id),guild_name=COALESCE(excluded.guild_name,guild_name),channel_name=COALESCE(excluded.channel_name,channel_name),delivery=excluded.delivery,mentions_only=excluded.mentions_only",
    on: db,
    with: [
      sqlight.text(bot),
      sqlight.text(channel_id),
      sqlight.nullable(sqlight.text, guild_id),
      sqlight.nullable(sqlight.text, guild_name),
      sqlight.nullable(sqlight.text, channel_name),
      sqlight.text(delivery),
      sqlight.int(mentions_only),
    ],
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/upsert_cursor.sql
pub fn upsert_cursor(
  db db: sqlight.Connection,
  bot bot: String,
  channel channel: String,
  message message: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO discord_cursors(bot,channel_id,last_seen) VALUES(@bot,@channel,@message) ON CONFLICT(bot,channel_id) DO UPDATE SET last_seen=excluded.last_seen WHERE (length(@message)>length(last_seen) OR (length(@message)=length(last_seen) AND @message COLLATE BINARY>last_seen))",
    on: db,
    with: [sqlight.text(bot), sqlight.text(channel), sqlight.text(message)],
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/upsert_instructor.sql
pub fn upsert_instructor(
  db db: sqlight.Connection,
  bot bot: String,
  user_id user_id: String,
  name name: Option(String),
  added_at added_at: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO discord_instructors(bot,user_id,name,added_at) VALUES(@bot,@user_id,@name,@added_at) ON CONFLICT(bot,user_id) DO UPDATE SET name=COALESCE(excluded.name,name)",
    on: db,
    with: [
      sqlight.text(bot),
      sqlight.text(user_id),
      sqlight.nullable(sqlight.text, name),
      sqlight.int(added_at),
    ],
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/visible.sql
pub fn visible(
  db db: sqlight.Connection,
  bot bot: String,
  channel channel: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST((SELECT count(*) FROM discord_channels WHERE bot=@bot AND channel_id=@channel)+(SELECT count(*) FROM discord_cursors WHERE bot=@bot AND channel_id=@channel) AS INTEGER) AS visible",
    on: db,
    with: [sqlight.text(bot), sqlight.text(channel)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_discord/ledger/sql/whitelisted.sql
pub fn whitelisted(
  db db: sqlight.Connection,
  bot bot: String,
  user_id user_id: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(1 AS INTEGER) AS present FROM discord_allowed WHERE bot=@bot AND user_id=@user_id",
    on: db,
    with: [sqlight.text(bot), sqlight.text(user_id)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}
