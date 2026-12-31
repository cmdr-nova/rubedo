-- albedo: script
-- One row says what the person chose; `bytes` is what their old rows take.
CREATE TABLE IF NOT EXISTS history_compression(
  id INTEGER PRIMARY KEY CHECK(id=1),
  choice TEXT NOT NULL CHECK(choice IN ('undecided','keep','compress','done')),
  bytes INTEGER,
  saved INTEGER NOT NULL DEFAULT 0,
  error TEXT
);
-- Each pass over the old rows that is still to finish, and how far it got.
CREATE TABLE IF NOT EXISTS history_compression_passes(
  name TEXT PRIMARY KEY,
  position INTEGER NOT NULL DEFAULT 0,
  through INTEGER NOT NULL DEFAULT 0,
  finished INTEGER NOT NULL DEFAULT 0
);
