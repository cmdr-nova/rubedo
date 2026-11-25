import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo_sdk/links/sql/create_workspace_links.sql
pub fn create_workspace_links(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/links/sql/create_workspace_links.sql",
      "CREATE TABLE IF NOT EXISTS workspace_links (\n  workspace TEXT PRIMARY KEY,\n  grp INTEGER NOT NULL,\n  linked_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))\n);\n\nCREATE INDEX IF NOT EXISTS workspace_links_grp ON workspace_links(grp);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_sdk/links/sql/linked_workspaces.sql
pub fn linked_workspaces(
  db db: sqlight.Connection,
  root root: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT workspace AS workspace FROM workspace_links WHERE workspace <> @root AND grp = (SELECT grp FROM workspace_links WHERE workspace = @root) ORDER BY linked_at, workspace",
    on: db,
    with: [sqlight.text(root)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}
