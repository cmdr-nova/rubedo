-- albedo: columns server:TEXT
DELETE FROM /* albedo: identifier */ mcp_channel_subscriptions /* albedo: end identifier */ WHERE session=@session RETURNING server
