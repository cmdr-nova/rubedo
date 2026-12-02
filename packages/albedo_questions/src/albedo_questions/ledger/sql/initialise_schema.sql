-- albedo: script
CREATE TABLE IF NOT EXISTS question_sets (
  id TEXT PRIMARY KEY NOT NULL,
  session TEXT NOT NULL,
  asker_name TEXT NOT NULL DEFAULT '',
  target_session TEXT,
  target_name TEXT NOT NULL DEFAULT '',
  title TEXT NOT NULL DEFAULT '',
  blocking INTEGER NOT NULL DEFAULT 1 CHECK(blocking IN (0, 1)),
  status TEXT NOT NULL DEFAULT 'open' CHECK(status IN ('open', 'answered', 'dismissed', 'withdrawn')),
  questions_json TEXT NOT NULL,
  answers_json TEXT,
  reason TEXT NOT NULL DEFAULT '',
  revision INTEGER NOT NULL DEFAULT 1,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  settled_at INTEGER,
  settled_via TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS question_sets_session_status
  ON question_sets(session, status, created_at);
CREATE INDEX IF NOT EXISTS question_sets_target_status
  ON question_sets(target_session, status, created_at)
  WHERE target_session IS NOT NULL;
