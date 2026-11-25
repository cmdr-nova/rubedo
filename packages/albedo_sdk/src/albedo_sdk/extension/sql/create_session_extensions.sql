-- albedo: script
CREATE TABLE IF NOT EXISTS session_extensions (
  session TEXT NOT NULL,
  name TEXT NOT NULL,
  enabled INTEGER NOT NULL CHECK(enabled IN (0,1)),
  PRIMARY KEY(session,name)
);
