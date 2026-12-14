-- albedo: columns session:TEXT, server:TEXT, uri:TEXT, status:TEXT, detail:TEXT?, created_at:INTEGER, source:TEXT
-- returns: ResourceRow
SELECT session,server,uri,status,detail,created_at,source FROM (
-- albedo: include sourced.sql.inc
) AS subscriptions WHERE session=@session AND source=@source AND server=@server AND uri=@uri
