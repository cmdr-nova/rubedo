-- albedo: script
CREATE TABLE IF NOT EXISTS photon_checkpoints (
      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      server TEXT NOT NULL, recipient TEXT NOT NULL, sequence INTEGER NOT NULL,
      PRIMARY KEY (session, server, recipient));
    CREATE TABLE IF NOT EXISTS photon_messages (
      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      server TEXT NOT NULL, recipient TEXT NOT NULL, guid TEXT NOT NULL,
      PRIMARY KEY (session, server, recipient, guid));
    CREATE TABLE IF NOT EXISTS photon_replies (
      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      server TEXT NOT NULL, recipient TEXT NOT NULL, guid TEXT NOT NULL,
      kind TEXT NOT NULL DEFAULT 'text', text TEXT NOT NULL, sent_guid TEXT,
      PRIMARY KEY (session, server, recipient, guid));
    CREATE TABLE IF NOT EXISTS photon_reactions (
      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      server TEXT NOT NULL, recipient TEXT NOT NULL, guid TEXT NOT NULL,
      attempted_at INTEGER NOT NULL,
      PRIMARY KEY (session, server, recipient, guid));
    CREATE INDEX IF NOT EXISTS photon_reactions_recent
      ON photon_reactions(session, server, recipient, attempted_at);
    CREATE TABLE IF NOT EXISTS photon_pending_reads (
      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      server TEXT NOT NULL, recipient TEXT NOT NULL, letter_id TEXT NOT NULL,
      PRIMARY KEY (session, server, recipient));
    CREATE TABLE IF NOT EXISTS photon_outbox (
      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      server TEXT NOT NULL, recipient TEXT NOT NULL, guid TEXT NOT NULL,
      text TEXT NOT NULL,
      PRIMARY KEY (session, server, recipient, guid));
    CREATE TABLE IF NOT EXISTS photon_sends (
      session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      server TEXT NOT NULL, recipient TEXT NOT NULL, send_key TEXT NOT NULL,
      client_id TEXT NOT NULL, kind TEXT NOT NULL DEFAULT 'text',
      text TEXT NOT NULL, sent_guid TEXT,
      PRIMARY KEY (session, server, recipient, send_key));
    CREATE TABLE IF NOT EXISTS photon_pairing (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      generation INTEGER NOT NULL,
      session TEXT, server TEXT, recipient TEXT);
