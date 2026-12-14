-- albedo: columns id:TEXT, session:TEXT, server:TEXT, fingerprint:TEXT, name:TEXT, arguments:TEXT, cursor:TEXT?, max_age_ms:INTEGER?, next_at:INTEGER, failures:INTEGER, status:TEXT, detail:TEXT?, truncated:INTEGER, seen:TEXT, seen_bytes:INTEGER, created_at:INTEGER, filtered:INTEGER, filter:TEXT?, pending:TEXT?, source:TEXT
-- returns: SubscriptionRow
SELECT id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending,source FROM (
-- albedo: include sourced.sql.inc
) AS subscriptions WHERE session=@session AND source=@source AND server=@server AND status='active' ORDER BY created_at,id LIMIT 1024
