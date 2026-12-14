-- albedo: columns id:TEXT
DELETE FROM /* albedo: identifier */ mcp_event_subscriptions /* albedo: end identifier */ WHERE id=@id AND session=@session RETURNING id
