-- albedo: add-columns
ALTER TABLE mcp_event_subscriptions ADD COLUMN filtered INTEGER NOT NULL DEFAULT 0 CHECK(filtered IN (0,1));
ALTER TABLE mcp_event_subscriptions ADD COLUMN filter TEXT;
ALTER TABLE mcp_event_subscriptions ADD COLUMN pending TEXT;
