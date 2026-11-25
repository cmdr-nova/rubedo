-- albedo: script
CREATE TABLE IF NOT EXISTS compaction_notes(session TEXT PRIMARY KEY,users INTEGER NOT NULL CHECK(users >= 0),fingerprint TEXT NOT NULL,text TEXT NOT NULL);
