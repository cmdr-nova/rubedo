-- albedo: script
CREATE TABLE IF NOT EXISTS skill_loads (
 session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
 name TEXT NOT NULL,
 scope TEXT NOT NULL,
 source TEXT NOT NULL,
 count INTEGER NOT NULL DEFAULT 1,
 first_at INTEGER NOT NULL,
 last_at INTEGER NOT NULL,
 PRIMARY KEY(session, name)
) WITHOUT ROWID;
