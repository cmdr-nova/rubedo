import albedo_sqlite
import albedo_sqlite/template
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/session/session_collection/sql/filtered_frequent.sql
///   src/albedo/session/session_collection/sql/filtered_recent.sql
pub type CollectionPageRow {
  CollectionPageRow(id: String, opens: Int, activity: Int)
}

fn collection_page_row_decoder() -> decode.Decoder(CollectionPageRow) {
  use id <- decode.field(0, decode.string)
  use opens <- decode.field(1, decode.int)
  use activity <- decode.field(2, decode.int)
  decode.success(CollectionPageRow(id:, opens:, activity:))
}

/// Generated from src/albedo/session/session_collection/sql/acp_predicate.sql
pub const acp_predicate = "AND s.acp=?"

/// Generated from src/albedo/session/session_collection/sql/archived_predicate.sql
pub const archived_predicate = "AND s.archived=?"

/// Generated from src/albedo/session/session_collection/sql/children_predicate.sql
pub const children_predicate = "AND (f.parent IS NOT NULL)=?"

/// Generated from src/albedo/session/session_collection/sql/empty_predicate.sql
pub const empty_predicate = "AND (COALESCE(s.transcript_count,0)=0)=?"

/// Generated from src/albedo/session/session_collection/sql/exclude_predicate.sql
pub const exclude_predicate = "AND s.id NOT IN (SELECT value FROM json_each(?))"

/// Generated from src/albedo/session/session_collection/sql/family_predicate.sql
pub const family_predicate =
  "AND s.id IN (WITH RECURSIVE members(id) AS (SELECT ? UNION SELECT f.session FROM session_family f JOIN members m ON f.parent=m.id) SELECT id FROM members)"

/// Generated from src/albedo/session/session_collection/sql/filtered_frequent.sql
pub fn filtered_frequent(
  db db: sqlight.Connection,
  predicates predicates: List(template.Predicate),
  limit limit: Int,
) -> Result(List(CollectionPageRow), String) {
  albedo_sqlite.rows(
    template.predicates(
      "SELECT s.id AS id, s.opens, COALESCE(s.activity_at,0) AS activity FROM sessions s LEFT JOIN session_family f ON f.session=s.id WHERE 1",
      " ORDER BY s.opens DESC,activity DESC,s.id ASC LIMIT @limit",
      predicates,
    ),
    on: db,
    with: template.bindings(predicates, then: [sqlight.int(limit)]),
    expecting: collection_page_row_decoder(),
  )
}

/// Generated from src/albedo/session/session_collection/sql/filtered_ids.sql
pub fn filtered_ids(
  db db: sqlight.Connection,
  predicates predicates: List(template.Predicate),
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    template.predicates(
      "SELECT s.id AS id FROM sessions s LEFT JOIN session_family f ON f.session=s.id WHERE 1",
      " ",
      predicates,
    ),
    on: db,
    with: template.bindings(predicates, then: []),
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/session/session_collection/sql/filtered_recent.sql
pub fn filtered_recent(
  db db: sqlight.Connection,
  predicates predicates: List(template.Predicate),
  limit limit: Int,
) -> Result(List(CollectionPageRow), String) {
  albedo_sqlite.rows(
    template.predicates(
      "SELECT s.id AS id, s.opens, COALESCE(s.activity_at,0) AS activity FROM sessions s LEFT JOIN session_family f ON f.session=s.id WHERE 1",
      " ORDER BY activity DESC,s.id ASC LIMIT @limit",
      predicates,
    ),
    on: db,
    with: template.bindings(predicates, then: [sqlight.int(limit)]),
    expecting: collection_page_row_decoder(),
  )
}

/// Generated from src/albedo/session/session_collection/sql/frequent_cursor.sql
pub const frequent_cursor =
  "AND (s.opens<? OR (s.opens=? AND (COALESCE(s.activity_at,0)<? OR (COALESCE(s.activity_at,0)=? AND s.id>?))))"

/// Generated from src/albedo/session/session_collection/sql/include_predicate.sql
pub const include_predicate = "AND s.id IN (SELECT value FROM json_each(?))"

/// Generated from src/albedo/session/session_collection/sql/parent_predicate.sql
pub const parent_predicate = "AND f.parent=?"

/// Generated from src/albedo/session/session_collection/sql/pinned_predicate.sql
pub const pinned_predicate = "AND s.pinned=?"

/// Generated from src/albedo/session/session_collection/sql/recent_cursor.sql
pub const recent_cursor =
  "AND (COALESCE(s.activity_at,0)<? OR (COALESCE(s.activity_at,0)=? AND s.id>?))"

/// Generated from src/albedo/session/session_collection/sql/roots_predicate.sql
pub const roots_predicate = "AND f.session IS NULL"

/// Generated from src/albedo/session/session_collection/sql/search_predicate.sql
pub const search_predicate =
  "-- A session matches when its title, its id prefix, or its working directory's\n-- last segment (the basename) holds the text. The path check runs first so the\n-- segment walk only runs on a candidate row.\nAND (\n  instr(lower(COALESCE(s.name,f.name,s.title)),lower(?))>0\n  OR instr(lower(s.id),lower(?))=1\n  OR (\n    instr(lower(COALESCE(s.cwd,'')),lower(?))>0\n    AND instr(lower(COALESCE((\n      WITH RECURSIVE remaining(path) AS (\n        SELECT s.cwd\n        UNION ALL\n        SELECT substr(path,instr(path,'/')+1) FROM remaining WHERE instr(path,'/')>0\n      )\n      SELECT path FROM remaining ORDER BY length(path) LIMIT 1\n    ),'')),lower(?))>0\n  )\n)"

/// Generated from src/albedo/session/session_collection/sql/visible_stage_predicate.sql
pub const visible_stage_predicate = "AND s.stage!=?"

/// Generated from src/albedo/session/session_collection/sql/workspace_predicate.sql
pub const workspace_predicate = "AND s.cwd=?"

/// Generated from src/albedo/session/session_collection/sql/workspaces.sql
pub type WorkspacesRow {
  WorkspacesRow(location: String, use_count: Int, activity_at: Option(Int))
}

/// Generated from src/albedo/session/session_collection/sql/workspaces.sql
pub fn workspaces(
  db db: sqlight.Connection,
  predicates predicates: List(template.Predicate),
  importing importing: String,
) -> Result(List(WorkspacesRow), String) {
  albedo_sqlite.rows(
    template.predicates(
      "SELECT s.cwd AS location, CAST(COUNT(*) AS INTEGER) AS use_count, CAST(MAX(s.last_assistant_at) AS INTEGER) AS activity_at FROM sessions s WHERE 1",
      " AND s.stage != @importing GROUP BY s.cwd ORDER BY s.cwd",
      predicates,
    ),
    on: db,
    with: template.bindings(predicates, then: [sqlight.text(importing)]),
    expecting: {
      use location <- decode.field(0, decode.string)
      use use_count <- decode.field(1, decode.int)
      use activity_at <- decode.field(2, decode.optional(decode.int))
      decode.success(WorkspacesRow(location:, use_count:, activity_at:))
    },
  )
}

/// Generated from src/albedo/session/session_collection/sql/worktree_predicate.sql
pub const worktree_predicate =
  "AND (\n  (\n    instr(s.cwd, ?) = 1\n    AND instr(trim(substr(s.cwd, length(?) + 1), '/'), '/') > 0\n  )\n  OR EXISTS (\n    SELECT 1 FROM worktrees\n    WHERE workspace = s.cwd OR path = s.cwd OR instr(s.cwd, path || '/') = 1\n  )\n) = ?"
