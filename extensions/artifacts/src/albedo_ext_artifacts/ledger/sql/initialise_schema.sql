-- albedo: script
CREATE TABLE IF NOT EXISTS artifacts (
 id TEXT PRIMARY KEY,
 key TEXT NOT NULL,
 session TEXT NOT NULL,
 workspace TEXT NOT NULL,
 title TEXT NOT NULL,
 version INTEGER NOT NULL,
 created_at INTEGER NOT NULL,
 updated_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS artifacts_by_change ON artifacts(updated_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS artifacts_by_session ON artifacts(session, updated_at DESC);
CREATE TABLE IF NOT EXISTS artifact_versions (
 artifact TEXT NOT NULL,
 version INTEGER NOT NULL,
 entry TEXT NOT NULL,
 manifest TEXT NOT NULL,
 bytes INTEGER NOT NULL,
 cell TEXT,
 created_at INTEGER NOT NULL,
 PRIMARY KEY (artifact, version)
);
CREATE TABLE IF NOT EXISTS artifact_files (
 hash TEXT PRIMARY KEY,
 size INTEGER NOT NULL,
 data BLOB NOT NULL
);
CREATE TABLE IF NOT EXISTS artifact_uploads (
 hash TEXT PRIMARY KEY,
 at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS artifact_state (
 artifact TEXT PRIMARY KEY,
 state TEXT NOT NULL,
 updated_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS artifact_errors (
 id INTEGER PRIMARY KEY AUTOINCREMENT,
 artifact TEXT NOT NULL,
 version INTEGER NOT NULL,
 at INTEGER NOT NULL,
 message TEXT NOT NULL,
 source TEXT NOT NULL,
 line INTEGER NOT NULL,
 column INTEGER NOT NULL,
 stack TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS artifact_errors_by_artifact ON artifact_errors(artifact, id);
