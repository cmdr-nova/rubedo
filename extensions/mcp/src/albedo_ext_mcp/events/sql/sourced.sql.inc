SELECT 'configured' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_event_subscriptions
UNION ALL
SELECT 'editor' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_editor_event_subscriptions
