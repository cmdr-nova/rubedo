-- albedo: columns session:TEXT, source:TEXT, server:TEXT, uri:TEXT
-- returns: WatchRow
SELECT session,source,server,uri FROM (
-- albedo: include sourced.sql.inc
) AS subscriptions ORDER BY source,server,uri,session LIMIT 4096
