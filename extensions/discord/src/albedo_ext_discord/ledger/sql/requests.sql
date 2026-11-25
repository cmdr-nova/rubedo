SELECT user_id,username,preview,last_at,count FROM discord_requests WHERE bot=@bot ORDER BY last_at DESC,user_id
