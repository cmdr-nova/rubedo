-- albedo: binds detail:TEXT
-- albedo: columns id:TEXT
UPDATE /* albedo: identifier */ mcp_event_subscriptions /* albedo: end identifier */ SET detail=@detail
WHERE session=@session AND server=@server AND status='active' AND fingerprint<>'' AND detail IS NOT @detail
RETURNING id
