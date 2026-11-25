import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_discord/channels/sql/channel_config.sql
///   src/albedo_ext_discord/channels/sql/channels.sql
pub type ChannelRow {
  ChannelRow(
    channel_id: String,
    guild_id: Option(String),
    guild_name: Option(String),
    channel_name: Option(String),
    delivery: String,
    mentions_only: Int,
  )
}

fn channel_row_decoder() -> decode.Decoder(ChannelRow) {
  use channel_id <- decode.field(0, decode.string)
  use guild_id <- decode.field(1, decode.optional(decode.string))
  use guild_name <- decode.field(2, decode.optional(decode.string))
  use channel_name <- decode.field(3, decode.optional(decode.string))
  use delivery <- decode.field(4, decode.string)
  use mentions_only <- decode.field(5, decode.int)
  decode.success(ChannelRow(
    channel_id:,
    guild_id:,
    guild_name:,
    channel_name:,
    delivery:,
    mentions_only:,
  ))
}

/// Generated from src/albedo_ext_discord/channels/sql/channel_config.sql
pub fn channel_config(
  db db: sqlight.Connection,
  bot bot: String,
  channel channel: String,
  parent_channel parent_channel: String,
) -> Result(List(ChannelRow), String) {
  albedo_sqlite.rows(
    "SELECT channel_id,guild_id,guild_name,channel_name,delivery,mentions_only FROM discord_channels WHERE bot=@bot AND channel_id IN (@channel,@parent_channel) ORDER BY channel_id=@channel DESC LIMIT 1",
    on: db,
    with: [
      sqlight.text(bot),
      sqlight.text(channel),
      sqlight.text(parent_channel),
    ],
    expecting: channel_row_decoder(),
  )
}

/// Generated from src/albedo_ext_discord/channels/sql/channels.sql
pub fn channels(
  db db: sqlight.Connection,
  bot bot: String,
) -> Result(List(ChannelRow), String) {
  albedo_sqlite.rows(
    "SELECT channel_id,guild_id,guild_name,channel_name,delivery,mentions_only FROM discord_channels WHERE bot=@bot ORDER BY guild_name,channel_name,channel_id",
    on: db,
    with: [sqlight.text(bot)],
    expecting: channel_row_decoder(),
  )
}
