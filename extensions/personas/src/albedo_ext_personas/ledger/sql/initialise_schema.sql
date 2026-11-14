-- albedo: script
CREATE TABLE IF NOT EXISTS persona_definitions (
  workspace TEXT NOT NULL,
  id TEXT NOT NULL,
  revision INTEGER NOT NULL,
  definition TEXT NOT NULL,
  metadata TEXT NOT NULL,
  PRIMARY KEY(workspace, id, revision)
);
CREATE TABLE IF NOT EXISTS persona_heads (
  workspace TEXT NOT NULL,
  id TEXT NOT NULL,
  revision INTEGER NOT NULL,
  archived INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY(workspace, id)
);
