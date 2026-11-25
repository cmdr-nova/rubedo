-- returns: ChannelRow
SELECT channel_id,guild_id,guild_name,channel_name,delivery,mentions_only FROM discord_channels WHERE bot=@bot AND channel_id IN (@channel,@parent_channel) ORDER BY channel_id=@channel DESC LIMIT 1
