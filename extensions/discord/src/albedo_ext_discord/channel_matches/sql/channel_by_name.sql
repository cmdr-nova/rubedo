-- returns: ChannelMatchRow
SELECT channel_id,ref,channel_name,guild_name FROM discord_channel_refs WHERE bot=@bot AND lower(channel_name)=lower(@name) ORDER BY ref
