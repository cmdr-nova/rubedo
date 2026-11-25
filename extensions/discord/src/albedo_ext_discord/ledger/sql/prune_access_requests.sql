-- albedo: binds request_limit:INTEGER
DELETE FROM discord_requests WHERE bot=@bot AND user_id NOT IN (SELECT user_id FROM discord_requests WHERE bot=@bot ORDER BY last_at DESC,user_id LIMIT @request_limit)
