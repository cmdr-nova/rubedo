-- albedo: columns id:TEXT
UPDATE mcp_event_subscriptions
SET failures=@failures,next_at=@next_at,detail=@detail
WHERE id=@id AND session=@session AND status='active'
RETURNING id
