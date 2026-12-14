-- albedo: columns id:TEXT
UPDATE /* albedo: identifier */ mcp_event_subscriptions /* albedo: end identifier */
SET fingerprint=@fingerprint
WHERE id=@id AND session=@session AND fingerprint=''
RETURNING id
