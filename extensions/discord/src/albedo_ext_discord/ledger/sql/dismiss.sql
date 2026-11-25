DELETE FROM discord_requests WHERE bot=@bot AND user_id=@user_id RETURNING user_id
