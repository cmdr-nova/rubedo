-- albedo: script
CREATE TABLE IF NOT EXISTS breaking_migrations (
  name TEXT PRIMARY KEY,
  recorded_at INTEGER NOT NULL
);
