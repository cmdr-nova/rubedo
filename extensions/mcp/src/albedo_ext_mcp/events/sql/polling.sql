-- returns: SubscriptionRow
SELECT id AS id!,session AS session!,server AS server,fingerprint AS fingerprint,name AS name,arguments AS arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_event_subscriptions WHERE session=@session AND server=@server AND status='active' ORDER BY created_at,id LIMIT 1024
