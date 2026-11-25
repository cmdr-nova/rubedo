DELETE FROM discord_allowed WHERE bot=@bot AND user_id=@user_id RETURNING user_id
