-- albedo: script
CREATE TABLE IF NOT EXISTS proxy_turns (
  token TEXT PRIMARY KEY NOT NULL,
  state BLOB NOT NULL,
  last_used INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS proxy_turns_last_used
  ON proxy_turns(last_used);
