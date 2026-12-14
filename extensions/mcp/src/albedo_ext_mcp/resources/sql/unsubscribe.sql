-- albedo: columns uri:TEXT
DELETE FROM /* albedo: identifier */ mcp_resource_subscriptions /* albedo: end identifier */ WHERE session=@session AND server=@server AND uri=@uri RETURNING uri
