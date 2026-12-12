-- albedo: script
CREATE TABLE IF NOT EXISTS proxy_files (
  id TEXT PRIMARY KEY NOT NULL,
  profile TEXT NOT NULL,
  filename TEXT NOT NULL,
  mime_type TEXT NOT NULL,
  bytes INTEGER NOT NULL,
  width INTEGER NOT NULL,
  height INTEGER NOT NULL,
  created INTEGER NOT NULL,
  last_used INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS proxy_files_last_used
  ON proxy_files(last_used);
CREATE INDEX IF NOT EXISTS proxy_files_created
  ON proxy_files(created);
