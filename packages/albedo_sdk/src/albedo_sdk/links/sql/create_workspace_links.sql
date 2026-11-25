-- albedo: script
CREATE TABLE IF NOT EXISTS workspace_links (
  workspace TEXT PRIMARY KEY,
  grp INTEGER NOT NULL,
  linked_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);

CREATE INDEX IF NOT EXISTS workspace_links_grp ON workspace_links(grp);
