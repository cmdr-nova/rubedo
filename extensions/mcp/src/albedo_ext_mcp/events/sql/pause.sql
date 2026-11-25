-- albedo: columns id:TEXT
UPDATE mcp_event_subscriptions
SET status='paused',failures=@failures,next_at=@next_at,detail=@detail
WHERE id=@id AND session=@session
RETURNING id
