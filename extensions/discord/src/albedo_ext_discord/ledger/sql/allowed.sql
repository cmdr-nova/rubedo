-- returns: AllowedRow
SELECT user_id,name,added_at FROM discord_allowed WHERE bot=@bot ORDER BY added_at,user_id
