-- albedo: columns id:TEXT
UPDATE /* albedo: identifier */ mcp_event_subscriptions /* albedo: end identifier */
SET failures=@failures,next_at=@next_at,detail=@detail
WHERE id=@id AND session=@session AND status='active'
RETURNING id
