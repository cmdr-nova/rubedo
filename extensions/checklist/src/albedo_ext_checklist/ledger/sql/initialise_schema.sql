-- albedo: script
CREATE TABLE IF NOT EXISTS checklist_items (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  session TEXT NOT NULL,
  text TEXT NOT NULL CHECK(length(trim(text)) > 0),
  done INTEGER NOT NULL DEFAULT 0 CHECK(done IN (0, 1)),
  completion_order INTEGER,
  reminded INTEGER NOT NULL DEFAULT 0 CHECK(reminded IN (0, 1)),
  created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);
CREATE INDEX IF NOT EXISTS checklist_items_session
  ON checklist_items(session, done, id);
