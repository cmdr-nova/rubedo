-- albedo: script
CREATE TABLE IF NOT EXISTS persona_definitions (
  workspace TEXT NOT NULL,
  id TEXT NOT NULL,
  revision INTEGER NOT NULL,
  definition TEXT NOT NULL,
  metadata TEXT NOT NULL,
  PRIMARY KEY(workspace, id, revision)
);
CREATE TABLE IF NOT EXISTS persona_file_baselines (
  workspace TEXT NOT NULL,
  id TEXT NOT NULL,
  revision INTEGER NOT NULL,
  source TEXT NOT NULL,
  PRIMARY KEY(workspace,id)
);
CREATE TABLE IF NOT EXISTS persona_heads (
  workspace TEXT NOT NULL,
  id TEXT NOT NULL,
  revision INTEGER NOT NULL,
  archived INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY(workspace, id)
);
INSERT OR IGNORE INTO persona_file_baselines(workspace,id,revision,source)
SELECT h.workspace,h.id,h.revision,json_extract(d.definition, '$.source')
FROM persona_heads h JOIN persona_definitions d USING(workspace,id,revision)
WHERE json_type(d.definition, '$.includes') IS NULL;
