-- albedo: columns uri:TEXT
DELETE FROM mcp_resource_subscriptions WHERE session=@session AND server=@server AND uri=@uri RETURNING uri
