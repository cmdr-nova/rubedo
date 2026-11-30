-- albedo: binds cursor:TEXT?,max_age_ms:INTEGER?,next_at:INTEGER,truncated:INTEGER,created_at:INTEGER,per_session:INTEGER,overall:INTEGER
-- returns: SubscriptionRow
INSERT INTO mcp_event_subscriptions(id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at)
SELECT @id,@session,@server,@fingerprint,@name,@arguments,@cursor,@max_age_ms,@next_at,0,'active',NULL,@truncated,'[]',2,@created_at
WHERE (SELECT count(*) FROM mcp_event_subscriptions WHERE session=@session) < @per_session
 AND (SELECT count(*) FROM mcp_event_subscriptions) < @overall
RETURNING id AS id!,session AS session!,server AS server,fingerprint AS fingerprint,name AS name,arguments AS arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending
