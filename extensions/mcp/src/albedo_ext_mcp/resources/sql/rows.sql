-- returns: WatchRow
SELECT session AS session!,server AS server!,uri AS uri! FROM mcp_resource_subscriptions ORDER BY server,uri,session LIMIT 4096
