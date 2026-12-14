-- albedo: columns session:TEXT, source:TEXT, server:TEXT
-- returns: PairRow
SELECT session,source,server FROM (
-- albedo: include sourced.sql.inc
) AS subscriptions ORDER BY session,source,server LIMIT 4096
