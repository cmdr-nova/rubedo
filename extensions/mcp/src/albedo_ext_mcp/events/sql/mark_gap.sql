-- albedo: columns id:TEXT
UPDATE mcp_event_subscriptions
SET truncated=1
WHERE id=@id AND session=@session AND status='active'
RETURNING id
