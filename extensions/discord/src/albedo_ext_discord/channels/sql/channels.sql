-- returns: ChannelRow
SELECT channel_id,guild_id,guild_name,channel_name,delivery,mentions_only FROM discord_channels WHERE bot=@bot ORDER BY guild_name,channel_name,channel_id
