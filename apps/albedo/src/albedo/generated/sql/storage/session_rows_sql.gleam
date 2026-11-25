import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/storage/session_rows/sql/all_summaries.sql
///   src/albedo/storage/session_rows/sql/find.sql
///   src/albedo/storage/session_rows/sql/summaries.sql
pub type SessionSummaryRow {
  SessionSummaryRow(
    id: String,
    given: String,
    family: Option(String),
    title: String,
    cwd: String,
    workspace: String,
  )
}

fn session_summary_row_decoder() -> decode.Decoder(SessionSummaryRow) {
  use id <- decode.field(0, decode.string)
  use given <- decode.field(1, decode.string)
  use family <- decode.field(2, decode.optional(decode.string))
  use title <- decode.field(3, decode.string)
  use cwd <- decode.field(4, decode.string)
  use workspace <- decode.field(5, decode.string)
  decode.success(SessionSummaryRow(
    id:,
    given:,
    family:,
    title:,
    cwd:,
    workspace:,
  ))
}

/// Generated from src/albedo/storage/session_rows/sql/acp_marker.sql
pub type AcpMarkerRow {
  AcpMarkerRow(acp: Int, acp_overlay_identities: String)
}

/// Generated from src/albedo/storage/session_rows/sql/acp_marker.sql
pub fn acp_marker(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(AcpMarkerRow), String) {
  albedo_sqlite.rows(
    "SELECT acp AS acp, acp_overlay_identities AS acp_overlay_identities FROM sessions WHERE id = @session",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use acp <- decode.field(0, decode.int)
      use acp_overlay_identities <- decode.field(1, decode.string)
      decode.success(AcpMarkerRow(acp:, acp_overlay_identities:))
    },
  )
}

/// Generated from src/albedo/storage/session_rows/sql/all_summaries.sql
pub fn all_summaries(
  db db: sqlight.Connection,
) -> Result(List(SessionSummaryRow), String) {
  albedo_sqlite.rows(
    "SELECT s.id AS id, COALESCE(s.name, '') AS given, f.name AS family, s.title, s.cwd, COALESCE(s.desired_workspace, s.cwd) AS workspace FROM sessions s LEFT JOIN session_family f ON f.session = s.id",
    on: db,
    with: [],
    expecting: session_summary_row_decoder(),
  )
}

/// Generated from src/albedo/storage/session_rows/sql/availability.sql
pub fn availability(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(deletion_id IS NULL AS INTEGER) AS available FROM sessions WHERE id = @session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/storage/session_rows/sql/context_use.sql
pub type ContextUseRow {
  ContextUseRow(pinned: Option(Int), usage_prompt_tokens: Option(Int))
}

/// Generated from src/albedo/storage/session_rows/sql/context_use.sql
pub fn context_use(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(ContextUseRow), String) {
  albedo_sqlite.rows(
    "SELECT pinned AS pinned, usage_prompt_tokens FROM sessions WHERE id = @session",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use pinned <- decode.field(0, decode.optional(decode.int))
      use usage_prompt_tokens <- decode.field(1, decode.optional(decode.int))
      decode.success(ContextUseRow(pinned:, usage_prompt_tokens:))
    },
  )
}

/// Generated from src/albedo/storage/session_rows/sql/exists.sql
pub fn exists(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT 1 AS present FROM sessions WHERE id = @session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/storage/session_rows/sql/find.sql
pub fn find(
  db db: sqlight.Connection,
  key key: String,
) -> Result(List(SessionSummaryRow), String) {
  albedo_sqlite.rows(
    "SELECT s.id AS id, COALESCE(s.name, '') AS given, f.name AS family, s.title, s.cwd, COALESCE(s.desired_workspace, s.cwd) AS workspace FROM sessions s LEFT JOIN session_family f ON f.session = s.id WHERE s.id = @key OR f.name = @key OR s.name = @key OR s.title = @key ORDER BY s.id = @key DESC, s.activity_seq DESC, s.rowid DESC LIMIT 1",
    on: db,
    with: [sqlight.text(key)],
    expecting: session_summary_row_decoder(),
  )
}

/// Generated from src/albedo/storage/session_rows/sql/importing.sql
pub fn importing(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM sessions WHERE stage = 'importing' AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))",
    on: db,
    with: [sqlight.text(ids)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/storage/session_rows/sql/names.sql
pub type NamesRow {
  NamesRow(id: String, given: String, family: Option(String), title: String)
}

/// Generated from src/albedo/storage/session_rows/sql/names.sql
pub fn names(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(NamesRow), String) {
  albedo_sqlite.rows(
    "SELECT s.id AS id, COALESCE(s.name, '') AS given, f.name AS family, s.title FROM sessions s LEFT JOIN session_family f ON f.session = s.id WHERE s.id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))",
    on: db,
    with: [sqlight.text(ids)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use given <- decode.field(1, decode.string)
      use family <- decode.field(2, decode.optional(decode.string))
      use title <- decode.field(3, decode.string)
      decode.success(NamesRow(id:, given:, family:, title:))
    },
  )
}

/// Generated from src/albedo/storage/session_rows/sql/occupied.sql
pub fn occupied(
  db db: sqlight.Connection,
  workspace workspace: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(1 AS INTEGER) AS present FROM sessions WHERE cwd = @workspace OR desired_workspace = @workspace LIMIT 1",
    on: db,
    with: [sqlight.text(workspace)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/storage/session_rows/sql/standing.sql
pub type StandingRow {
  StandingRow(importing: Int, moved: Int)
}

/// Generated from src/albedo/storage/session_rows/sql/standing.sql
pub fn standing(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(StandingRow), String) {
  albedo_sqlite.rows(
    "SELECT CAST(stage = 'importing' AS INTEGER) AS importing, CAST(moved IS NOT NULL AS INTEGER) AS moved FROM sessions WHERE id = @session",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use importing <- decode.field(0, decode.int)
      use moved <- decode.field(1, decode.int)
      decode.success(StandingRow(importing:, moved:))
    },
  )
}

/// Generated from src/albedo/storage/session_rows/sql/summaries.sql
pub fn summaries(
  db db: sqlight.Connection,
  ids ids: String,
) -> Result(List(SessionSummaryRow), String) {
  albedo_sqlite.rows(
    "SELECT s.id AS id, COALESCE(s.name, '') AS given, f.name AS family, s.title, s.cwd, COALESCE(s.desired_workspace, s.cwd) AS workspace FROM sessions s LEFT JOIN session_family f ON f.session = s.id WHERE s.id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))",
    on: db,
    with: [sqlight.text(ids)],
    expecting: session_summary_row_decoder(),
  )
}

/// Generated from src/albedo/storage/session_rows/sql/workspaces.sql
pub type WorkspacesRow {
  WorkspacesRow(location: String, use_count: Int, activity_at: Option(Int))
}

/// Generated from src/albedo/storage/session_rows/sql/workspaces.sql
pub fn workspaces(
  db db: sqlight.Connection,
  importing importing: String,
) -> Result(List(WorkspacesRow), String) {
  albedo_sqlite.rows(
    "SELECT cwd AS location, CAST(COUNT(*) AS INTEGER) AS use_count, CAST(MAX(last_assistant_at) AS INTEGER) AS activity_at FROM sessions WHERE stage != @importing GROUP BY cwd ORDER BY cwd",
    on: db,
    with: [sqlight.text(importing)],
    expecting: {
      use location <- decode.field(0, decode.string)
      use use_count <- decode.field(1, decode.int)
      use activity_at <- decode.field(2, decode.optional(decode.int))
      decode.success(WorkspacesRow(location:, use_count:, activity_at:))
    },
  )
}
