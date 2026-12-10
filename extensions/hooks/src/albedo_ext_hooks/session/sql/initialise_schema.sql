-- albedo: script
CREATE TABLE IF NOT EXISTS session_hooks (
 session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
 name TEXT NOT NULL,
 event TEXT NOT NULL,
 matcher TEXT NOT NULL DEFAULT '',
 source TEXT NOT NULL,
 PRIMARY KEY(session, name)
) WITHOUT ROWID;
