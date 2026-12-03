import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo_ext_links/ledger/sql/canonical.sql
pub type CanonicalRow {
  CanonicalRow(workspace: String, origin: String)
}

/// Generated from src/albedo_ext_links/ledger/sql/canonical.sql
pub fn canonical(
  db db: sqlight.Connection,
  root root: String,
) -> Result(List(CanonicalRow), String) {
  albedo_sqlite.rows(
    "SELECT conflict.workspace AS workspace, conflict.origin FROM link_migration_conflicts AS conflict JOIN workspace_links AS alias ON alias.workspace=conflict.workspace LEFT JOIN workspace_links AS origin ON origin.workspace=conflict.origin WHERE conflict.origin=@root OR alias.grp=(SELECT grp FROM workspace_links WHERE workspace=@root) OR origin.grp=(SELECT grp FROM workspace_links WHERE workspace=@root) ORDER BY conflict.workspace",
    on: db,
    with: [sqlight.text(root)],
    expecting: {
      use workspace <- decode.field(0, decode.string)
      use origin <- decode.field(1, decode.string)
      decode.success(CanonicalRow(workspace:, origin:))
    },
  )
}

/// Generated from src/albedo_ext_links/ledger/sql/count_group_members.sql
pub fn count_group_members(
  db db: sqlight.Connection,
  workspace workspace: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(max(1,(SELECT count(*) FROM workspace_links WHERE grp=(SELECT grp FROM workspace_links WHERE workspace=@workspace))) AS INTEGER) AS value",
    on: db,
    with: [sqlight.text(workspace)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_links/ledger/sql/delete_group_member.sql
pub fn delete_group_member(
  db db: sqlight.Connection,
  member member: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM workspace_links WHERE workspace=@member",
    on: db,
    with: [sqlight.text(member)],
  )
}

/// Generated from src/albedo_ext_links/ledger/sql/delete_singleton_groups.sql
pub fn delete_singleton_groups(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM workspace_links WHERE grp IN (SELECT grp FROM workspace_links GROUP BY grp HAVING count(*)<2)",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo_ext_links/ledger/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_links/ledger/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS link_migration_conflicts (workspace TEXT PRIMARY KEY, origin TEXT NOT NULL);\nCREATE TABLE IF NOT EXISTS link_revision_clock (id INTEGER PRIMARY KEY CHECK(id=1), value INTEGER NOT NULL); INSERT OR IGNORE INTO link_revision_clock VALUES(1,1); CREATE TABLE IF NOT EXISTS link_revisions (workspace TEXT PRIMARY KEY, revision INTEGER NOT NULL);\nCREATE TRIGGER IF NOT EXISTS link_revision_insert AFTER INSERT ON workspace_links BEGIN UPDATE link_revision_clock SET value=value+1 WHERE id=1; INSERT OR REPLACE INTO link_revisions SELECT workspace,(SELECT value FROM link_revision_clock WHERE id=1) FROM workspace_links WHERE grp=NEW.grp; END;\nCREATE TRIGGER IF NOT EXISTS link_revision_update AFTER UPDATE OF grp ON workspace_links BEGIN UPDATE link_revision_clock SET value=value+1 WHERE id=1; INSERT OR REPLACE INTO link_revisions SELECT workspace,(SELECT value FROM link_revision_clock WHERE id=1) FROM workspace_links WHERE grp IN (OLD.grp,NEW.grp); END;\nCREATE TRIGGER IF NOT EXISTS link_revision_delete AFTER DELETE ON workspace_links BEGIN UPDATE link_revision_clock SET value=value+1 WHERE id=1; INSERT OR REPLACE INTO link_revisions SELECT workspace,(SELECT value FROM link_revision_clock WHERE id=1) FROM workspace_links WHERE grp=OLD.grp; INSERT OR REPLACE INTO link_revisions VALUES(OLD.workspace,(SELECT value FROM link_revision_clock WHERE id=1)); END;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_links/ledger/sql/insert_group_member.sql
pub fn insert_group_member(
  db db: sqlight.Connection,
  member member: Option(String),
  target target: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO workspace_links(workspace,grp) VALUES(@member,@target) ON CONFLICT(workspace) DO NOTHING",
    on: db,
    with: [sqlight.nullable(sqlight.text, member), sqlight.int(target)],
  )
}

/// Generated from src/albedo_ext_links/ledger/sql/linked_workspaces.sql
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

/// Generated from src/albedo_ext_links/ledger/sql/move_group_members.sql
pub fn move_group_members(
  db db: sqlight.Connection,
  target target: Int,
  old old: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE workspace_links SET grp=@target WHERE grp=@old",
    on: db,
    with: [sqlight.int(target), sqlight.int(old)],
  )
}

/// Generated from src/albedo_ext_links/ledger/sql/next_group_id.sql
pub fn next_group_id(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(coalesce(max(grp),0)+1 AS INTEGER) AS value FROM workspace_links",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_links/ledger/sql/page.sql
pub fn page(
  db db: sqlight.Connection,
  workspace workspace: String,
  limit limit: Int,
  offset offset: Int,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT workspace AS workspace FROM workspace_links WHERE grp=(SELECT grp FROM workspace_links WHERE workspace=@workspace) ORDER BY workspace=@workspace DESC,linked_at,workspace LIMIT @limit OFFSET @offset",
    on: db,
    with: [sqlight.text(workspace), sqlight.int(limit), sqlight.int(offset)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_links/ledger/sql/read_link_revision.sql
pub fn read_link_revision(
  db db: sqlight.Connection,
  workspace workspace: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(coalesce((SELECT revision FROM link_revisions WHERE workspace=@workspace),1) AS INTEGER) AS value",
    on: db,
    with: [sqlight.text(workspace)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_links/ledger/sql/read_merge_groups.sql
pub fn read_merge_groups(
  db db: sqlight.Connection,
  workspace workspace: String,
  other other: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT grp FROM workspace_links WHERE workspace IN (@workspace,@other) ORDER BY workspace=@workspace DESC",
    on: db,
    with: [sqlight.text(workspace), sqlight.text(other)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_links/ledger/sql/read_workspace_group.sql
pub fn read_workspace_group(
  db db: sqlight.Connection,
  workspace workspace: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT grp FROM workspace_links WHERE workspace=@workspace",
    on: db,
    with: [sqlight.text(workspace)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}
