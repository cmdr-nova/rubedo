-- albedo: columns id:TEXT
UPDATE /* albedo: identifier */ mcp_event_subscriptions /* albedo: end identifier */
SET filtered=1,filter=@filter
WHERE id=@id AND session=@session
RETURNING id
