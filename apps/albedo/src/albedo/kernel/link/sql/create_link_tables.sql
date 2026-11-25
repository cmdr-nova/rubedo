-- albedo: script
CREATE TABLE IF NOT EXISTS kernel_links (
      session TEXT PRIMARY KEY, kernel TEXT NOT NULL UNIQUE, token TEXT NOT NULL,
      run_dir TEXT NOT NULL, cwd TEXT NOT NULL, modules TEXT NOT NULL,
      pid INTEGER, pgid INTEGER, leader TEXT, epoch INTEGER NOT NULL DEFAULT 0,
      out_seq INTEGER NOT NULL DEFAULT 0, groups TEXT NOT NULL DEFAULT '{}',
      created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')));
    CREATE TABLE IF NOT EXISTS kernel_outbox (
      session TEXT NOT NULL, kernel TEXT NOT NULL, seq INTEGER NOT NULL,
      frame BLOB NOT NULL, PRIMARY KEY (session, kernel, seq));
    CREATE TABLE IF NOT EXISTS kernel_calls (
      kernel TEXT NOT NULL, call TEXT NOT NULL, reply_seq INTEGER,
      PRIMARY KEY (kernel, call));
    CREATE INDEX IF NOT EXISTS kernel_calls_reply
      ON kernel_calls (kernel, reply_seq) WHERE reply_seq IS NOT NULL;
    CREATE TABLE IF NOT EXISTS kernel_lost (
      session TEXT PRIMARY KEY, jobs TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS kernel_orphans (
      kernel TEXT PRIMARY KEY, session TEXT NOT NULL, run_dir TEXT NOT NULL,
      cwd TEXT NOT NULL, pid INTEGER, pgid INTEGER, leader TEXT,
      groups TEXT NOT NULL DEFAULT '{}', home TEXT, orphaned_at INTEGER NOT NULL,
      announced INTEGER NOT NULL DEFAULT 0);
