SELECT CAST((SELECT count(*) FROM discord_channels WHERE bot=@bot AND channel_id=@channel)+(SELECT count(*) FROM discord_cursors WHERE bot=@bot AND channel_id=@channel) AS INTEGER) AS visible!
