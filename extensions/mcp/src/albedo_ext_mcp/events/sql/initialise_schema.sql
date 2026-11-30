-- albedo: script
CREATE TABLE IF NOT EXISTS mcp_event_subscriptions (
 id TEXT PRIMARY KEY,
 session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
 server TEXT NOT NULL,
 fingerprint TEXT NOT NULL,
 name TEXT NOT NULL,
 arguments TEXT NOT NULL,
 cursor TEXT,
 max_age_ms INTEGER,
 next_at INTEGER NOT NULL,
 failures INTEGER NOT NULL DEFAULT 0 CHECK(failures >= 0),
 status TEXT NOT NULL DEFAULT 'active' CHECK(status IN ('active','paused')),
 detail TEXT,
 truncated INTEGER NOT NULL DEFAULT 0 CHECK(truncated IN (0,1)),
 seen TEXT NOT NULL DEFAULT '[]',
 seen_bytes INTEGER NOT NULL DEFAULT 2 CHECK(seen_bytes >= 0),
 created_at INTEGER NOT NULL,
 filtered INTEGER NOT NULL DEFAULT 0 CHECK(filtered IN (0,1)),
 filter TEXT,
 pending TEXT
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
