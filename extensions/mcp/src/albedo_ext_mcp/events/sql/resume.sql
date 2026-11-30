-- returns: SubscriptionRow
UPDATE mcp_event_subscriptions
SET status='active',failures=0,detail=NULL,next_at=@next_at
WHERE id=@id AND session=@session AND status='paused'
RETURNING id AS id!,session AS session!,server AS server,fingerprint AS fingerprint,name AS name,arguments AS arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending
