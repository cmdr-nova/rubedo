-- albedo: columns id:TEXT
DELETE FROM mcp_event_subscriptions WHERE id=@id AND session=@session RETURNING id
