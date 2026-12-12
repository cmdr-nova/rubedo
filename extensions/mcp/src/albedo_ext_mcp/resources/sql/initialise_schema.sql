-- albedo: script
CREATE TABLE IF NOT EXISTS mcp_resource_subscriptions (
 session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
 server TEXT NOT NULL,
 uri TEXT NOT NULL,
 status TEXT NOT NULL DEFAULT 'connecting' CHECK(status IN ('connecting','listening','unavailable')),
 detail TEXT,
 created_at INTEGER NOT NULL,
 PRIMARY KEY(session, server, uri)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS mcp_resource_subscriptions_server ON mcp_resource_subscriptions(server, uri);
CREATE TRIGGER IF NOT EXISTS mcp_resource_subscriptions_capacity
BEFORE INSERT ON mcp_resource_subscriptions
WHEN (SELECT count(*) FROM mcp_resource_subscriptions) >= 4096
  OR (SELECT count(*) FROM mcp_resource_subscriptions WHERE session=NEW.session) >= 64
BEGIN
 SELECT RAISE(ABORT, 'MCP resource subscription capacity exceeded');
END;
