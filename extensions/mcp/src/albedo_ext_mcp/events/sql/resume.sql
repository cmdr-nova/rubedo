-- albedo: columns id:TEXT
UPDATE /* albedo: identifier */ mcp_event_subscriptions /* albedo: end identifier */
SET status='active',failures=0,detail=NULL,next_at=@next_at
WHERE id=@id AND session=@session AND status='paused'
RETURNING id
