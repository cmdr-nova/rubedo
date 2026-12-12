-- albedo: binds detail:TEXT?
-- albedo: columns uri:TEXT
UPDATE mcp_resource_subscriptions SET status=@status,detail=@detail
WHERE server=@server AND uri=@uri AND (status<>@status OR detail IS NOT @detail)
RETURNING uri
