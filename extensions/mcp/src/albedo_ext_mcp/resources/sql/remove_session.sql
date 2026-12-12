-- albedo: columns uri:TEXT
DELETE FROM mcp_resource_subscriptions WHERE session=@session RETURNING uri
