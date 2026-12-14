-- albedo: script
CREATE TABLE IF NOT EXISTS proxy_responses (
  id TEXT PRIMARY KEY NOT NULL,
  previous TEXT,
  profile TEXT NOT NULL,
  system TEXT,
  fingerprint TEXT NOT NULL,
  thread TEXT,
  input BLOB NOT NULL,
  output BLOB NOT NULL,
  last_used INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS proxy_responses_last_used
  ON proxy_responses(last_used);
