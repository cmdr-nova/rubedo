-- albedo: script
CREATE TABLE IF NOT EXISTS compaction_notes(session TEXT PRIMARY KEY,users INTEGER NOT NULL CHECK(users >= 0),fingerprint TEXT NOT NULL,digest TEXT,text TEXT NOT NULL);
