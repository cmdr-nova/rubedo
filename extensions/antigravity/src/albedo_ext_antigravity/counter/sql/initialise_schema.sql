-- albedo: script
CREATE TABLE IF NOT EXISTS antigravity_request_state(session TEXT PRIMARY KEY,trajectory TEXT NOT NULL,next_request INTEGER NOT NULL CHECK(typeof(next_request)='integer' AND next_request>0));
