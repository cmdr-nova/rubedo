import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo_ext_discord/refs/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_discord/refs/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS discord_channel_refs (\n bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,\n channel_id TEXT NOT NULL,\n ref INTEGER NOT NULL,\n guild_name TEXT,\n channel_name TEXT,\n PRIMARY KEY(bot,channel_id),\n UNIQUE(bot,ref)\n);\nCREATE TABLE IF NOT EXISTS discord_message_refs (\n bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,\n channel_id TEXT NOT NULL,\n number INTEGER NOT NULL,\n message_id TEXT NOT NULL,\n author_id TEXT,\n author_name TEXT,\n excerpt TEXT,\n PRIMARY KEY(bot,channel_id,number),\n UNIQUE(bot,channel_id,message_id)\n);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_discord/refs/sql/resolve_message.sql
pub fn resolve_message(
  db db: sqlight.Connection,
  bot bot: String,
  channel channel: String,
  number number: Int,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT message_id FROM discord_message_refs WHERE bot=@bot AND channel_id=@channel AND number=@number",
    on: db,
    with: [sqlight.text(bot), sqlight.text(channel), sqlight.int(number)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_discord/refs/sql/upsert_channel.sql
pub type UpsertChannelRow {
  UpsertChannelRow(
    ref: Int,
    channel_name: Option(String),
    guild_name: Option(String),
  )
}

/// Generated from src/albedo_ext_discord/refs/sql/upsert_channel.sql
pub fn upsert_channel(
  db db: sqlight.Connection,
  bot bot: String,
  channel channel: String,
  guild guild: Option(String),
  name name: Option(String),
  observed observed: Int,
) -> Result(List(UpsertChannelRow), String) {
  albedo_sqlite.rows(
    "INSERT INTO discord_channel_refs(bot,channel_id,ref,guild_name,channel_name) VALUES(@bot,@channel,(SELECT coalesce(max(ref),0)+1 FROM discord_channel_refs WHERE bot=@bot),@guild,@name) ON CONFLICT(bot,channel_id) DO UPDATE SET guild_name=CASE WHEN @observed=1 THEN coalesce(excluded.guild_name,guild_name) ELSE coalesce(guild_name,excluded.guild_name) END, channel_name=CASE WHEN @observed=1 THEN coalesce(excluded.channel_name,channel_name) ELSE coalesce(channel_name,excluded.channel_name) END RETURNING ref,channel_name,guild_name",
    on: db,
    with: [
      sqlight.text(bot),
      sqlight.text(channel),
      sqlight.nullable(sqlight.text, guild),
      sqlight.nullable(sqlight.text, name),
      sqlight.int(observed),
    ],
    expecting: {
      use ref <- decode.field(0, decode.int)
      use channel_name <- decode.field(1, decode.optional(decode.string))
      use guild_name <- decode.field(2, decode.optional(decode.string))
      decode.success(UpsertChannelRow(ref:, channel_name:, guild_name:))
    },
  )
}

/// Generated from src/albedo_ext_discord/refs/sql/upsert_message.sql
pub type UpsertMessageRow {
  UpsertMessageRow(
    number: Int,
    author_id: Option(String),
    author_name: Option(String),
    excerpt: Option(String),
  )
}

/// Generated from src/albedo_ext_discord/refs/sql/upsert_message.sql
pub fn upsert_message(
  db db: sqlight.Connection,
  bot bot: String,
  channel channel: String,
  message message: String,
  author_id author_id: Option(String),
  author author: Option(String),
  excerpt excerpt: Option(String),
) -> Result(List(UpsertMessageRow), String) {
  albedo_sqlite.rows(
    "INSERT INTO discord_message_refs(bot,channel_id,number,message_id,author_id,author_name,excerpt) VALUES(@bot,@channel,(SELECT coalesce(max(number),0)+1 FROM discord_message_refs WHERE bot=@bot AND channel_id=@channel),@message,@author_id,@author,@excerpt) ON CONFLICT(bot,channel_id,message_id) DO UPDATE SET author_id=coalesce(excluded.author_id,author_id), author_name=coalesce(excluded.author_name,author_name), excerpt=coalesce(excluded.excerpt,excerpt) RETURNING number,author_id,author_name,excerpt",
    on: db,
    with: [
      sqlight.text(bot),
      sqlight.text(channel),
      sqlight.text(message),
      sqlight.nullable(sqlight.text, author_id),
      sqlight.nullable(sqlight.text, author),
      sqlight.nullable(sqlight.text, excerpt),
    ],
    expecting: {
      use number <- decode.field(0, decode.int)
      use author_id <- decode.field(1, decode.optional(decode.string))
      use author_name <- decode.field(2, decode.optional(decode.string))
      use excerpt <- decode.field(3, decode.optional(decode.string))
      decode.success(UpsertMessageRow(
        number:,
        author_id:,
        author_name:,
        excerpt:,
      ))
    },
  )
}
