-- albedo: script
CREATE TABLE IF NOT EXISTS paperclips (
 id INTEGER PRIMARY KEY AUTOINCREMENT,
 topic TEXT NOT NULL CHECK(topic IN ('harness','workflow','bug','user','other')),
 title TEXT NOT NULL DEFAULT '',
 message TEXT NOT NULL CHECK(length(trim(message)) > 0),
 suggestion TEXT NOT NULL DEFAULT '',
 reply TEXT NOT NULL DEFAULT '',
 resolution TEXT NOT NULL DEFAULT '',
 resolved_by TEXT,
 status TEXT NOT NULL DEFAULT 'open' CHECK(status IN ('open','acknowledged','resolved','dismissed')),
 session TEXT,
 cwd TEXT NOT NULL,
 created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
 revision INTEGER NOT NULL DEFAULT 1,
 updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);
CREATE INDEX IF NOT EXISTS paperclips_session ON paperclips(session);
