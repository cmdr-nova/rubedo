-- returns: SubscriptionRow
UPDATE mcp_event_subscriptions
SET filtered=0,filter=NULL,pending=NULL,next_at=MIN(next_at,@now),truncated=CASE WHEN pending IS NOT NULL AND cursor IS NULL THEN 1 ELSE truncated END
WHERE id=@id AND session=@session
RETURNING id AS id!,session AS session!,server AS server,fingerprint AS fingerprint,name AS name,arguments AS arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending
