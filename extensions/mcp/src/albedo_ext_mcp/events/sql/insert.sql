-- albedo: binds cursor:TEXT?,max_age_ms:INTEGER?,next_at:INTEGER,truncated:INTEGER,created_at:INTEGER,per_session:INTEGER,overall:INTEGER
-- albedo: columns id:TEXT
INSERT INTO /* albedo: identifier */ mcp_event_subscriptions /* albedo: end identifier */(id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at)
SELECT @id,@session,@server,@fingerprint,@name,@arguments,@cursor,@max_age_ms,@next_at,0,'active',NULL,@truncated,'[]',2,@created_at
WHERE (SELECT count(*) FROM (
-- albedo: include sourced.sql.inc
) AS subscriptions WHERE session=@session) < @per_session
 AND (SELECT count(*) FROM (
-- albedo: include sourced.sql.inc
) AS subscriptions) < @overall
RETURNING id
