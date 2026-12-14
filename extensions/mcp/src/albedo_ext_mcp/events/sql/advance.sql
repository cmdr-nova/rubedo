-- albedo: columns id:TEXT
UPDATE /* albedo: identifier */ mcp_event_subscriptions /* albedo: end identifier */
SET cursor=@cursor,next_at=@next_at,failures=0,detail=NULL,truncated=@truncated,seen=@seen,seen_bytes=@seen_bytes,pending=NULL
WHERE id=@id AND session=@session
RETURNING id
