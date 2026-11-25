-- albedo: script
CREATE TABLE IF NOT EXISTS honcho_bindings (
  session TEXT NOT NULL PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,
  grant_token TEXT NOT NULL, endpoint TEXT NOT NULL, workspace TEXT NOT NULL,
  human TEXT NOT NULL, assistant TEXT NOT NULL, remote TEXT NOT NULL,
  cursor INTEGER NOT NULL, start_seq INTEGER NOT NULL, floor_seq INTEGER NOT NULL, backfill_cursor INTEGER NOT NULL DEFAULT -1,
  revision INTEGER NOT NULL DEFAULT 0, blocked TEXT NOT NULL DEFAULT '', last_delivery INTEGER NOT NULL DEFAULT 0,
  next_attempt INTEGER NOT NULL DEFAULT 0, failures INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS honcho_outbox (
  session TEXT NOT NULL REFERENCES honcho_bindings(session) ON DELETE CASCADE,
  seq INTEGER NOT NULL, part INTEGER NOT NULL, peer TEXT NOT NULL,
  source_key TEXT NOT NULL, content TEXT NOT NULL, created TEXT,
  attempted INTEGER NOT NULL DEFAULT 0,
  copy_remote TEXT NOT NULL DEFAULT '', copy_source TEXT NOT NULL DEFAULT '', copy_receipt TEXT NOT NULL DEFAULT '',
  PRIMARY KEY(session,seq,part)
);
CREATE INDEX IF NOT EXISTS honcho_due ON honcho_bindings(next_attempt);
CREATE TABLE IF NOT EXISTS honcho_boundaries (
  session TEXT NOT NULL PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,
  floor_seq INTEGER NOT NULL, require_bind INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS honcho_receipts (
  session TEXT NOT NULL REFERENCES honcho_bindings(session) ON DELETE CASCADE,
  seq INTEGER NOT NULL, part INTEGER NOT NULL, source_key TEXT NOT NULL, receipt TEXT NOT NULL,
  PRIMARY KEY (session,seq,part)
);
CREATE TABLE IF NOT EXISTS honcho_forks (
  session TEXT NOT NULL PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,
  parent TEXT NOT NULL, parent_remote TEXT NOT NULL, parent_grant TEXT NOT NULL,
  parent_revision INTEGER NOT NULL, cutoff INTEGER NOT NULL, state TEXT NOT NULL DEFAULT 'available'
);
CREATE TABLE IF NOT EXISTS honcho_fork_runs (
  session TEXT NOT NULL REFERENCES honcho_forks(session) ON DELETE CASCADE,
  first_seq INTEGER NOT NULL, last_seq INTEGER NOT NULL, delta INTEGER NOT NULL,
  PRIMARY KEY (session,first_seq)
);
CREATE TABLE IF NOT EXISTS honcho_discord_jobs (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  bot TEXT NOT NULL, epoch TEXT NOT NULL, channel TEXT NOT NULL, author TEXT NOT NULL, message TEXT NOT NULL,
  grant_token TEXT NOT NULL, target TEXT NOT NULL, content TEXT NOT NULL,
  recall INTEGER NOT NULL, created TEXT,
  attempted INTEGER NOT NULL DEFAULT 0,
  next_attempt INTEGER NOT NULL DEFAULT 0, failures INTEGER NOT NULL DEFAULT 0,
  UNIQUE(bot,channel,message)
);
CREATE INDEX IF NOT EXISTS honcho_discord_pending ON honcho_discord_jobs(session,id);
CREATE INDEX IF NOT EXISTS honcho_discord_due ON honcho_discord_jobs(session,next_attempt,id);
CREATE TABLE IF NOT EXISTS honcho_owner_epochs (
  session TEXT NOT NULL PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,
  epoch TEXT NOT NULL
);
