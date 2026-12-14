-- albedo: script
CREATE TABLE IF NOT EXISTS mcp_resource_subscriptions (
-- albedo: include subscription_columns.sql.inc
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS mcp_resource_subscriptions_server ON mcp_resource_subscriptions(server, uri);
CREATE TRIGGER IF NOT EXISTS mcp_resource_subscriptions_capacity
BEFORE INSERT ON mcp_resource_subscriptions
WHEN (SELECT count(*) FROM mcp_resource_subscriptions) >= 4096
  OR (SELECT count(*) FROM mcp_resource_subscriptions WHERE session=NEW.session) >= 64
BEGIN
 SELECT RAISE(ABORT, 'MCP resource subscription capacity exceeded');
END;
CREATE TABLE IF NOT EXISTS mcp_editor_resource_subscriptions (
-- albedo: include subscription_columns.sql.inc
) WITHOUT ROWID;
CREATE TRIGGER IF NOT EXISTS mcp_editor_resource_subscriptions_capacity
BEFORE INSERT ON mcp_editor_resource_subscriptions
WHEN (SELECT count(*) FROM mcp_resource_subscriptions) + (SELECT count(*) FROM mcp_editor_resource_subscriptions) >= 4096
  OR (SELECT count(*) FROM mcp_resource_subscriptions WHERE session=NEW.session) + (SELECT count(*) FROM mcp_editor_resource_subscriptions WHERE session=NEW.session) >= 64
BEGIN
 SELECT RAISE(ABORT, 'MCP resource subscription capacity exceeded');
END;
