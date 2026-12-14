-- albedo: binds detail:TEXT?
-- albedo: columns server:TEXT
UPDATE /* albedo: identifier */ mcp_channel_subscriptions /* albedo: end identifier */ SET status=@status,detail=@detail
WHERE session=@session AND server=@server AND (status<>@status OR detail IS NOT @detail)
RETURNING server
