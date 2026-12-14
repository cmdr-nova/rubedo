-- albedo: binds now:INTEGER
-- albedo: columns session:TEXT, source:TEXT, server:TEXT
-- returns: DuePairRow
SELECT DISTINCT session,source,server FROM (
-- albedo: include sourced.sql.inc
) AS subscriptions WHERE status='active' AND next_at<=@now ORDER BY session,source,server LIMIT 4096
