-- albedo: binds detail:TEXT?
-- albedo: columns server:TEXT
UPDATE mcp_channel_subscriptions SET status=@status,detail=@detail
WHERE session=@session AND server=@server AND (status<>@status OR detail IS NOT @detail)
RETURNING server
