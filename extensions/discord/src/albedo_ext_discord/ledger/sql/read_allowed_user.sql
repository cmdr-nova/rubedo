-- returns: AllowedRow
SELECT user_id,name,added_at FROM discord_allowed WHERE bot=@bot AND user_id=@user_id
