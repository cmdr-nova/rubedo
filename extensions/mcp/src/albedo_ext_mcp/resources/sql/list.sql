-- returns: ResourceRow
SELECT session AS session!,server AS server!,uri AS uri!,status AS status!,detail,created_at AS created_at! FROM mcp_resource_subscriptions WHERE session=@session ORDER BY server,uri LIMIT 64
