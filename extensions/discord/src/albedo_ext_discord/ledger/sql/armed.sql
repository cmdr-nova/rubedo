SELECT coalesce(channel_name,channel_id) AS channel! FROM discord_channels WHERE bot=@id ORDER BY 1
