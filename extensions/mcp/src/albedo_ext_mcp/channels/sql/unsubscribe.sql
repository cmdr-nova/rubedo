-- albedo: columns server:TEXT
DELETE FROM mcp_channel_subscriptions WHERE session=@session AND server=@server RETURNING server
