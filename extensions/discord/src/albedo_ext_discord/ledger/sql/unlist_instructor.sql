DELETE FROM discord_instructors WHERE bot=@bot AND user_id=@user_id RETURNING user_id
