UPDATE discord_cursors SET last_seen=@message
WHERE bot=@bot AND channel_id=@channel AND
-- albedo: include newer_cursor_predicate.sql.inc
