import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_discord/channel_matches/sql/channel_by_guild.sql
///   src/albedo_ext_discord/channel_matches/sql/channel_by_name.sql
///   src/albedo_ext_discord/channel_matches/sql/channel_by_ref.sql
pub type ChannelMatchRow {
  ChannelMatchRow(
    channel_id: String,
    ref: Int,
    channel_name: Option(String),
    guild_name: Option(String),
  )
}

fn channel_match_row_decoder() -> decode.Decoder(ChannelMatchRow) {
  use channel_id <- decode.field(0, decode.string)
  use ref <- decode.field(1, decode.int)
  use channel_name <- decode.field(2, decode.optional(decode.string))
  use guild_name <- decode.field(3, decode.optional(decode.string))
  decode.success(ChannelMatchRow(channel_id:, ref:, channel_name:, guild_name:))
}

/// Generated from src/albedo_ext_discord/channel_matches/sql/channel_by_guild.sql
pub fn channel_by_guild(
  db db: sqlight.Connection,
  bot bot: String,
  name name: String,
  guild guild: String,
) -> Result(List(ChannelMatchRow), String) {
  albedo_sqlite.rows(
    "SELECT channel_id,ref,channel_name,guild_name FROM discord_channel_refs WHERE bot=@bot AND lower(channel_name)=lower(@name) AND lower(guild_name)=lower(@guild) ORDER BY ref",
    on: db,
    with: [sqlight.text(bot), sqlight.text(name), sqlight.text(guild)],
    expecting: channel_match_row_decoder(),
  )
}

/// Generated from src/albedo_ext_discord/channel_matches/sql/channel_by_name.sql
pub fn channel_by_name(
  db db: sqlight.Connection,
  bot bot: String,
  name name: String,
) -> Result(List(ChannelMatchRow), String) {
  albedo_sqlite.rows(
    "SELECT channel_id,ref,channel_name,guild_name FROM discord_channel_refs WHERE bot=@bot AND lower(channel_name)=lower(@name) ORDER BY ref",
    on: db,
    with: [sqlight.text(bot), sqlight.text(name)],
    expecting: channel_match_row_decoder(),
  )
}

/// Generated from src/albedo_ext_discord/channel_matches/sql/channel_by_ref.sql
pub fn channel_by_ref(
  db db: sqlight.Connection,
  bot bot: String,
  ref ref: Int,
) -> Result(List(ChannelMatchRow), String) {
  albedo_sqlite.rows(
    "SELECT channel_id,ref,channel_name,guild_name FROM discord_channel_refs WHERE bot=@bot AND ref=@ref ORDER BY ref",
    on: db,
    with: [sqlight.text(bot), sqlight.int(ref)],
    expecting: channel_match_row_decoder(),
  )
}
