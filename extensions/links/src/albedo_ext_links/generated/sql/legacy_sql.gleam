import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo_ext_links/legacy/sql/clear_conflicts.sql
pub fn clear_conflicts(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run("DELETE FROM link_migration_conflicts", on: db, with: [])
}

/// Generated from src/albedo_ext_links/legacy/sql/insert_membership.sql
pub fn insert_membership(
  db db: sqlight.Connection,
  workspace workspace: String,
  grp grp: Int,
  linked_at linked_at: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO workspace_links(workspace,grp,linked_at) SELECT @workspace,@grp,@linked_at WHERE NOT EXISTS (SELECT 1 FROM workspace_links WHERE workspace=@workspace)",
    on: db,
    with: [sqlight.text(workspace), sqlight.int(grp), sqlight.text(linked_at)],
  )
}

/// Generated from src/albedo_ext_links/legacy/sql/is_installed.sql
pub fn is_installed(db db: sqlight.Connection) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT name AS name FROM sqlite_schema WHERE type='table' AND name='link_migration_conflicts'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_links/legacy/sql/memberships.sql
pub type MembershipsRow {
  MembershipsRow(workspace: String, grp: Int, linked_at: String)
}

/// Generated from src/albedo_ext_links/legacy/sql/memberships.sql
pub fn memberships(
  db db: sqlight.Connection,
) -> Result(List(MembershipsRow), String) {
  albedo_sqlite.rows(
    "SELECT workspace AS workspace,grp,linked_at FROM workspace_links ORDER BY grp,linked_at,workspace",
    on: db,
    with: [],
    expecting: {
      use workspace <- decode.field(0, decode.string)
      use grp <- decode.field(1, decode.int)
      use linked_at <- decode.field(2, decode.string)
      decode.success(MembershipsRow(workspace:, grp:, linked_at:))
    },
  )
}

/// Generated from src/albedo_ext_links/legacy/sql/record_conflict.sql
pub fn record_conflict(
  db db: sqlight.Connection,
  workspace workspace: Option(String),
  origin origin: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO link_migration_conflicts(workspace,origin) VALUES(@workspace,@origin)",
    on: db,
    with: [sqlight.nullable(sqlight.text, workspace), sqlight.text(origin)],
  )
}

/// Generated from src/albedo_ext_links/legacy/sql/update_membership.sql
pub fn update_membership(
  db db: sqlight.Connection,
  grp grp: Int,
  linked_at linked_at: String,
  workspace workspace: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE workspace_links SET grp=@grp,linked_at=min(linked_at,@linked_at) WHERE workspace=@workspace",
    on: db,
    with: [sqlight.int(grp), sqlight.text(linked_at), sqlight.text(workspace)],
  )
}
