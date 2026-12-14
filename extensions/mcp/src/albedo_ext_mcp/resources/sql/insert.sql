-- albedo: binds session:TEXT,source:TEXT,server:TEXT,uri:TEXT,created_at:INTEGER,overall:INTEGER
-- albedo: columns uri:TEXT
INSERT INTO /* albedo: identifier */ mcp_resource_subscriptions /* albedo: end identifier */(session,server,uri,status,detail,created_at)
SELECT @session,@server,@uri,coalesce(watched.status,'connecting'),watched.detail,@created_at
FROM (SELECT 1) LEFT JOIN (SELECT status,detail FROM (
-- albedo: include sourced.sql.inc
) AS subscriptions WHERE source=@source AND server=@server AND uri=@uri AND (@source='configured' OR session=@session) LIMIT 1) AS watched
WHERE (SELECT count(*) FROM (
-- albedo: include sourced.sql.inc
) AS subscriptions) < @overall
RETURNING uri
