INSERT INTO discord_cursors(bot,channel_id,last_seen) VALUES(@bot,@channel,@message)
ON CONFLICT(bot,channel_id) DO UPDATE SET last_seen=excluded.last_seen
WHERE
-- albedo: include newer_cursor_predicate.sql.inc
