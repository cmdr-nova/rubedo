-- albedo: columns id:TEXT
UPDATE /* albedo: identifier */ mcp_event_subscriptions /* albedo: end identifier */
SET pending=@pending,next_at=@next_at,truncated=@truncated,detail=NULL
WHERE id=@id AND session=@session
RETURNING id
