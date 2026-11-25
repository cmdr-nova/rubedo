-- albedo: script
CREATE TABLE IF NOT EXISTS work (
 id INTEGER PRIMARY KEY AUTOINCREMENT,
 title TEXT NOT NULL CHECK(length(trim(title)) > 0),
 notes TEXT NOT NULL DEFAULT '',
 status TEXT NOT NULL DEFAULT 'open' CHECK(status IN ('open','active','blocked','done','cancelled')),
 parent INTEGER REFERENCES work(id),
 session TEXT,
 run TEXT CHECK(run IS NULL OR session IS NOT NULL),
 cwd TEXT NOT NULL DEFAULT '__albedo_legacy__',
 revision INTEGER NOT NULL DEFAULT 1,
 created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
 updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);
CREATE INDEX IF NOT EXISTS work_parent ON work(parent);
CREATE INDEX IF NOT EXISTS work_session ON work(session);
