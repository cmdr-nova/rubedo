-- returns: BotRow
SELECT
-- albedo: include bot_columns.sql.inc
FROM discord_bots b WHERE b.enabled=1 AND b.session IN (SELECT value FROM json_each(@sessions)) ORDER BY b.name
