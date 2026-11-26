-- albedo: columns id:TEXT
DELETE FROM mcp_event_subscriptions WHERE session=@session RETURNING id
