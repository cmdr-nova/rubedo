-- albedo: script
CREATE TABLE IF NOT EXISTS mcp_event_subscriptions (
-- albedo: include subscription_columns.sql.inc
);
CREATE INDEX IF NOT EXISTS mcp_event_subscriptions_session ON mcp_event_subscriptions(session);
CREATE INDEX IF NOT EXISTS mcp_event_subscriptions_due ON mcp_event_subscriptions(status,next_at);
CREATE TRIGGER IF NOT EXISTS mcp_event_subscriptions_capacity
BEFORE INSERT ON mcp_event_subscriptions
WHEN (SELECT count(*) FROM mcp_event_subscriptions) >= 4096
  OR (SELECT count(*) FROM mcp_event_subscriptions WHERE session=NEW.session) >= 1024
BEGIN
 SELECT RAISE(ABORT, 'MCP Events stored subscription capacity exceeded');
END;
CREATE TABLE IF NOT EXISTS mcp_editor_event_subscriptions (
-- albedo: include subscription_columns.sql.inc
);
CREATE INDEX IF NOT EXISTS mcp_editor_event_subscriptions_session ON mcp_editor_event_subscriptions(session);
CREATE INDEX IF NOT EXISTS mcp_editor_event_subscriptions_due ON mcp_editor_event_subscriptions(status,next_at);
CREATE TRIGGER IF NOT EXISTS mcp_editor_event_subscriptions_capacity
BEFORE INSERT ON mcp_editor_event_subscriptions
WHEN (SELECT count(*) FROM mcp_event_subscriptions) + (SELECT count(*) FROM mcp_editor_event_subscriptions) >= 4096
  OR (SELECT count(*) FROM mcp_event_subscriptions WHERE session=NEW.session) + (SELECT count(*) FROM mcp_editor_event_subscriptions WHERE session=NEW.session) >= 1024
BEGIN
 SELECT RAISE(ABORT, 'MCP Events stored subscription capacity exceeded');
END;
