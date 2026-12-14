-- albedo: binds session:TEXT?
-- returns: WatcherRow
SELECT session AS session!,uri AS uri! FROM /* albedo: identifier */ mcp_resource_subscriptions /* albedo: end identifier */ WHERE server=@server AND (@session IS NULL OR session=@session) ORDER BY session,uri LIMIT 4096
