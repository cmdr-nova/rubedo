-- albedo: binds overall:INTEGER
-- returns: ResourceRow
INSERT INTO mcp_resource_subscriptions(session,server,uri,status,detail,created_at)
SELECT @session,@server,@uri,coalesce(watched.status,'connecting'),watched.detail,@created_at
FROM (SELECT 1) LEFT JOIN (SELECT status,detail FROM mcp_resource_subscriptions WHERE server=@server AND uri=@uri LIMIT 1) AS watched
WHERE (SELECT count(*) FROM mcp_resource_subscriptions) < @overall
RETURNING session AS session!,server AS server!,uri AS uri!,status AS status!,detail,created_at AS created_at!
