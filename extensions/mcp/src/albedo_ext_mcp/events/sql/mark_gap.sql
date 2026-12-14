-- albedo: columns id:TEXT
UPDATE /* albedo: identifier */ mcp_event_subscriptions /* albedo: end identifier */
SET truncated=1
WHERE id=@id AND session=@session AND status='active'
RETURNING id
