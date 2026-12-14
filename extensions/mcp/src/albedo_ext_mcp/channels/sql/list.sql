-- albedo: columns session:TEXT, server:TEXT, status:TEXT, detail:TEXT?, created_at:INTEGER, source:TEXT
-- returns: ChannelRow
SELECT session,server,status,detail,created_at,source FROM (
-- albedo: include sourced.sql.inc
) AS subscriptions WHERE session=@session AND source=@source ORDER BY server LIMIT 64
