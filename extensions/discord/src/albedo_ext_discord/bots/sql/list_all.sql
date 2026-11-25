-- returns: OverviewRow
SELECT
-- albedo: include bot_columns.sql.inc
-- albedo: include overview_counts.sql.inc
FROM discord_bots b ORDER BY b.session,b.name
