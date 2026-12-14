 session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
 server TEXT NOT NULL,
 uri TEXT NOT NULL,
 status TEXT NOT NULL DEFAULT 'connecting' CHECK(status IN ('connecting','listening','unavailable')),
 detail TEXT,
 created_at INTEGER NOT NULL,
 PRIMARY KEY(session, server, uri)
