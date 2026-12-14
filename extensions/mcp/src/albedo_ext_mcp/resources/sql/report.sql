-- albedo: binds detail:TEXT?,session:TEXT?
-- albedo: columns uri:TEXT
UPDATE /* albedo: identifier */ mcp_resource_subscriptions /* albedo: end identifier */ SET status=@status,detail=@detail
WHERE server=@server AND uri=@uri AND (@session IS NULL OR session=@session) AND (status<>@status OR detail IS NOT @detail)
RETURNING uri
