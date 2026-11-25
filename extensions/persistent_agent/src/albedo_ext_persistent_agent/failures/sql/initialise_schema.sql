-- albedo: script
CREATE TABLE IF NOT EXISTS persistent_agent_failed_merge(session TEXT NOT NULL, nodes TEXT NOT NULL, failed_ms INTEGER NOT NULL, PRIMARY KEY(session, nodes));
