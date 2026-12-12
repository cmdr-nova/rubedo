-- returns: WatcherRow
SELECT session AS session!,uri AS uri! FROM mcp_resource_subscriptions WHERE server=@server ORDER BY session,uri LIMIT 4096
