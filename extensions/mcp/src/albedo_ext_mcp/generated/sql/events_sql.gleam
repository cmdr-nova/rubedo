import albedo_sqlite
import albedo_sqlite/identifier
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_mcp/events/sql/due_pairs.sql
pub type DuePairRow {
  DuePairRow(session: String, source: String, server: String)
}

/// Shared return type for queries in this directory:
///   src/albedo_ext_mcp/events/sql/identity.sql
///   src/albedo_ext_mcp/events/sql/list.sql
///   src/albedo_ext_mcp/events/sql/owned.sql
///   src/albedo_ext_mcp/events/sql/polling.sql
pub type SubscriptionRow {
  SubscriptionRow(
    id: String,
    session: String,
    server: String,
    fingerprint: String,
    name: String,
    arguments: String,
    cursor: Option(String),
    max_age_ms: Option(Int),
    next_at: Int,
    failures: Int,
    status: String,
    detail: Option(String),
    truncated: Int,
    seen: String,
    seen_bytes: Int,
    created_at: Int,
    filtered: Int,
    filter: Option(String),
    pending: Option(String),
    source: String,
  )
}

fn due_pair_row_decoder() -> decode.Decoder(DuePairRow) {
  use session <- decode.field(0, decode.string)
  use source <- decode.field(1, decode.string)
  use server <- decode.field(2, decode.string)
  decode.success(DuePairRow(session:, source:, server:))
}

fn subscription_row_decoder() -> decode.Decoder(SubscriptionRow) {
  use id <- decode.field(0, decode.string)
  use session <- decode.field(1, decode.string)
  use server <- decode.field(2, decode.string)
  use fingerprint <- decode.field(3, decode.string)
  use name <- decode.field(4, decode.string)
  use arguments <- decode.field(5, decode.string)
  use cursor <- decode.field(6, decode.optional(decode.string))
  use max_age_ms <- decode.field(7, decode.optional(decode.int))
  use next_at <- decode.field(8, decode.int)
  use failures <- decode.field(9, decode.int)
  use status <- decode.field(10, decode.string)
  use detail <- decode.field(11, decode.optional(decode.string))
  use truncated <- decode.field(12, decode.int)
  use seen <- decode.field(13, decode.string)
  use seen_bytes <- decode.field(14, decode.int)
  use created_at <- decode.field(15, decode.int)
  use filtered <- decode.field(16, decode.int)
  use filter <- decode.field(17, decode.optional(decode.string))
  use pending <- decode.field(18, decode.optional(decode.string))
  use source <- decode.field(19, decode.string)
  decode.success(SubscriptionRow(
    id:,
    session:,
    server:,
    fingerprint:,
    name:,
    arguments:,
    cursor:,
    max_age_ms:,
    next_at:,
    failures:,
    status:,
    detail:,
    truncated:,
    seen:,
    seen_bytes:,
    created_at:,
    filtered:,
    filter:,
    pending:,
    source:,
  ))
}

/// Generated from src/albedo_ext_mcp/events/sql/add_filter_columns.sql
pub fn add_filter_columns(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_ext_mcp/events/sql/add_filter_columns.sql",
      #("mcp_event_subscriptions", [
        #(
          "filtered",
          "ALTER TABLE mcp_event_subscriptions ADD COLUMN filtered INTEGER NOT NULL DEFAULT 0 CHECK(filtered IN (0,1));",
        ),
        #(
          "filter",
          "ALTER TABLE mcp_event_subscriptions ADD COLUMN filter TEXT;",
        ),
        #(
          "pending",
          "ALTER TABLE mcp_event_subscriptions ADD COLUMN pending TEXT;",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo_ext_mcp/events/sql/advance.sql
pub fn advance(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  cursor cursor: Option(String),
  next_at next_at: Int,
  truncated truncated: Int,
  seen seen: String,
  seen_bytes seen_bytes: Int,
  id id: String,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE "
      <> identifier.sql(table)
      <> " SET cursor=@cursor,next_at=@next_at,failures=0,detail=NULL,truncated=@truncated,seen=@seen,seen_bytes=@seen_bytes,pending=NULL WHERE id=@id AND session=@session RETURNING id",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, cursor),
      sqlight.int(next_at),
      sqlight.int(truncated),
      sqlight.text(seen),
      sqlight.int(seen_bytes),
      sqlight.text(id),
      sqlight.text(session),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/bind.sql
pub fn bind(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  fingerprint fingerprint: String,
  id id: String,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE "
      <> identifier.sql(table)
      <> " SET fingerprint=@fingerprint WHERE id=@id AND session=@session AND fingerprint='' RETURNING id",
    on: db,
    with: [sqlight.text(fingerprint), sqlight.text(id), sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/clear_filter.sql
pub fn clear_filter(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  now now: Int,
  id id: String,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE "
      <> identifier.sql(table)
      <> " SET filtered=0,filter=NULL,pending=NULL,next_at=MIN(next_at,@now),truncated=CASE WHEN pending IS NOT NULL AND cursor IS NULL THEN 1 ELSE truncated END WHERE id=@id AND session=@session RETURNING id",
    on: db,
    with: [sqlight.int(now), sqlight.text(id), sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/due_pairs.sql
pub fn due_pairs(
  db db: sqlight.Connection,
  now now: Int,
) -> Result(List(DuePairRow), String) {
  albedo_sqlite.rows(
    "SELECT DISTINCT session,source,server FROM ( SELECT 'configured' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_event_subscriptions UNION ALL SELECT 'editor' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_editor_event_subscriptions ) AS subscriptions WHERE status='active' AND next_at<=@now ORDER BY session,source,server LIMIT 4096",
    on: db,
    with: [sqlight.int(now)],
    expecting: due_pair_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/hold_pending.sql
pub fn hold_pending(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  pending pending: Option(String),
  next_at next_at: Int,
  truncated truncated: Int,
  id id: String,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE "
      <> identifier.sql(table)
      <> " SET pending=@pending,next_at=@next_at,truncated=@truncated,detail=NULL WHERE id=@id AND session=@session RETURNING id",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, pending),
      sqlight.int(next_at),
      sqlight.int(truncated),
      sqlight.text(id),
      sqlight.text(session),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/identity.sql
pub fn identity(
  db db: sqlight.Connection,
  session session: String,
  source source: String,
  server server: String,
  name name: String,
  arguments arguments: String,
) -> Result(List(SubscriptionRow), String) {
  albedo_sqlite.rows(
    "SELECT id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending,source FROM ( SELECT 'configured' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_event_subscriptions UNION ALL SELECT 'editor' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_editor_event_subscriptions ) AS subscriptions WHERE session=@session AND source=@source AND server=@server AND name=@name AND arguments=@arguments",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(source),
      sqlight.text(server),
      sqlight.text(name),
      sqlight.text(arguments),
    ],
    expecting: subscription_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_mcp/events/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS mcp_event_subscriptions (\n id TEXT PRIMARY KEY,\n session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n server TEXT NOT NULL,\n fingerprint TEXT NOT NULL,\n name TEXT NOT NULL,\n arguments TEXT NOT NULL,\n cursor TEXT,\n max_age_ms INTEGER,\n next_at INTEGER NOT NULL,\n failures INTEGER NOT NULL DEFAULT 0 CHECK(failures >= 0),\n status TEXT NOT NULL DEFAULT 'active' CHECK(status IN ('active','paused')),\n detail TEXT,\n truncated INTEGER NOT NULL DEFAULT 0 CHECK(truncated IN (0,1)),\n seen TEXT NOT NULL DEFAULT '[]',\n seen_bytes INTEGER NOT NULL DEFAULT 2 CHECK(seen_bytes >= 0),\n created_at INTEGER NOT NULL,\n filtered INTEGER NOT NULL DEFAULT 0 CHECK(filtered IN (0,1)),\n filter TEXT,\n pending TEXT\n);\nCREATE INDEX IF NOT EXISTS mcp_event_subscriptions_session ON mcp_event_subscriptions(session);\nCREATE INDEX IF NOT EXISTS mcp_event_subscriptions_due ON mcp_event_subscriptions(status,next_at);\nCREATE TRIGGER IF NOT EXISTS mcp_event_subscriptions_capacity\nBEFORE INSERT ON mcp_event_subscriptions\nWHEN (SELECT count(*) FROM mcp_event_subscriptions) >= 4096\n  OR (SELECT count(*) FROM mcp_event_subscriptions WHERE session=NEW.session) >= 1024\nBEGIN\n SELECT RAISE(ABORT, 'MCP Events stored subscription capacity exceeded');\nEND;\nCREATE TABLE IF NOT EXISTS mcp_editor_event_subscriptions (\n id TEXT PRIMARY KEY,\n session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n server TEXT NOT NULL,\n fingerprint TEXT NOT NULL,\n name TEXT NOT NULL,\n arguments TEXT NOT NULL,\n cursor TEXT,\n max_age_ms INTEGER,\n next_at INTEGER NOT NULL,\n failures INTEGER NOT NULL DEFAULT 0 CHECK(failures >= 0),\n status TEXT NOT NULL DEFAULT 'active' CHECK(status IN ('active','paused')),\n detail TEXT,\n truncated INTEGER NOT NULL DEFAULT 0 CHECK(truncated IN (0,1)),\n seen TEXT NOT NULL DEFAULT '[]',\n seen_bytes INTEGER NOT NULL DEFAULT 2 CHECK(seen_bytes >= 0),\n created_at INTEGER NOT NULL,\n filtered INTEGER NOT NULL DEFAULT 0 CHECK(filtered IN (0,1)),\n filter TEXT,\n pending TEXT\n);\nCREATE INDEX IF NOT EXISTS mcp_editor_event_subscriptions_session ON mcp_editor_event_subscriptions(session);\nCREATE INDEX IF NOT EXISTS mcp_editor_event_subscriptions_due ON mcp_editor_event_subscriptions(status,next_at);\nCREATE TRIGGER IF NOT EXISTS mcp_editor_event_subscriptions_capacity\nBEFORE INSERT ON mcp_editor_event_subscriptions\nWHEN (SELECT count(*) FROM mcp_event_subscriptions) + (SELECT count(*) FROM mcp_editor_event_subscriptions) >= 4096\n  OR (SELECT count(*) FROM mcp_event_subscriptions WHERE session=NEW.session) + (SELECT count(*) FROM mcp_editor_event_subscriptions WHERE session=NEW.session) >= 1024\nBEGIN\n SELECT RAISE(ABORT, 'MCP Events stored subscription capacity exceeded');\nEND;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/insert.sql
pub fn insert(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  id id: String,
  session session: String,
  server server: String,
  fingerprint fingerprint: String,
  name name: String,
  arguments arguments: String,
  cursor cursor: Option(String),
  max_age_ms max_age_ms: Option(Int),
  next_at next_at: Int,
  truncated truncated: Int,
  created_at created_at: Int,
  per_session per_session: Int,
  overall overall: Int,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "INSERT INTO "
      <> identifier.sql(table)
      <> " (id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at) SELECT @id,@session,@server,@fingerprint,@name,@arguments,@cursor,@max_age_ms,@next_at,0,'active',NULL,@truncated,'[]',2,@created_at WHERE (SELECT count(*) FROM ( SELECT 'configured' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_event_subscriptions UNION ALL SELECT 'editor' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_editor_event_subscriptions ) AS subscriptions WHERE session=@session) < @per_session AND (SELECT count(*) FROM ( SELECT 'configured' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_event_subscriptions UNION ALL SELECT 'editor' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_editor_event_subscriptions ) AS subscriptions) < @overall RETURNING id",
    on: db,
    with: [
      sqlight.text(id),
      sqlight.text(session),
      sqlight.text(server),
      sqlight.text(fingerprint),
      sqlight.text(name),
      sqlight.text(arguments),
      sqlight.nullable(sqlight.text, cursor),
      sqlight.nullable(sqlight.int, max_age_ms),
      sqlight.int(next_at),
      sqlight.int(truncated),
      sqlight.int(created_at),
      sqlight.int(per_session),
      sqlight.int(overall),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/keep_alive.sql
pub fn keep_alive(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  next_at next_at: Int,
  id id: String,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE "
      <> identifier.sql(table)
      <> " SET next_at=@next_at,detail=NULL WHERE id=@id AND session=@session AND status='active' RETURNING id",
    on: db,
    with: [sqlight.int(next_at), sqlight.text(id), sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/list.sql
pub fn list(
  db db: sqlight.Connection,
  session session: String,
  source source: String,
) -> Result(List(SubscriptionRow), String) {
  albedo_sqlite.rows(
    "SELECT id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending,source FROM ( SELECT 'configured' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_event_subscriptions UNION ALL SELECT 'editor' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_editor_event_subscriptions ) AS subscriptions WHERE session=@session AND source=@source ORDER BY created_at,id LIMIT 1024",
    on: db,
    with: [sqlight.text(session), sqlight.text(source)],
    expecting: subscription_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/mark_gap.sql
pub fn mark_gap(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  id id: String,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE "
      <> identifier.sql(table)
      <> " SET truncated=1 WHERE id=@id AND session=@session AND status='active' RETURNING id",
    on: db,
    with: [sqlight.text(id), sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/owned.sql
pub fn owned(
  db db: sqlight.Connection,
  id id: String,
  session session: String,
) -> Result(List(SubscriptionRow), String) {
  albedo_sqlite.rows(
    "SELECT id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending,source FROM ( SELECT 'configured' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_event_subscriptions UNION ALL SELECT 'editor' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_editor_event_subscriptions ) AS subscriptions WHERE id=@id AND session=@session",
    on: db,
    with: [sqlight.text(id), sqlight.text(session)],
    expecting: subscription_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/pause.sql
pub fn pause(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  failures failures: Int,
  next_at next_at: Int,
  detail detail: Option(String),
  id id: String,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE "
      <> identifier.sql(table)
      <> " SET status='paused',failures=@failures,next_at=@next_at,detail=@detail WHERE id=@id AND session=@session RETURNING id",
    on: db,
    with: [
      sqlight.int(failures),
      sqlight.int(next_at),
      sqlight.nullable(sqlight.text, detail),
      sqlight.text(id),
      sqlight.text(session),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/polling.sql
pub fn polling(
  db db: sqlight.Connection,
  session session: String,
  source source: String,
  server server: String,
) -> Result(List(SubscriptionRow), String) {
  albedo_sqlite.rows(
    "SELECT id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending,source FROM ( SELECT 'configured' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_event_subscriptions UNION ALL SELECT 'editor' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_editor_event_subscriptions ) AS subscriptions WHERE session=@session AND source=@source AND server=@server AND status='active' ORDER BY created_at,id LIMIT 1024",
    on: db,
    with: [sqlight.text(session), sqlight.text(source), sqlight.text(server)],
    expecting: subscription_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/reattach.sql
pub fn reattach(
  db db: sqlight.Connection,
  now now: Int,
  session session: String,
  detail detail: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE mcp_editor_event_subscriptions SET next_at=@now WHERE session=@session AND status='active' AND detail=@detail RETURNING server",
    on: db,
    with: [sqlight.int(now), sqlight.text(session), sqlight.text(detail)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/release_counts.sql
pub type ReleaseCountsRow {
  ReleaseCountsRow(
    event_subscriptions: Int,
    pending_batches: Int,
    due_polls: Int,
    paused_events: Int,
    truncated_events: Int,
    channel_subscriptions: Int,
    resource_subscriptions: Int,
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/release_counts.sql
pub fn release_counts(
  db db: sqlight.Connection,
  now now: Int,
) -> Result(List(ReleaseCountsRow), String) {
  albedo_sqlite.rows(
    "SELECT (SELECT COUNT(*) FROM mcp_event_subscriptions)+(SELECT COUNT(*) FROM mcp_editor_event_subscriptions) AS event_subscriptions, (SELECT COUNT(*) FROM mcp_event_subscriptions WHERE pending IS NOT NULL)+(SELECT COUNT(*) FROM mcp_editor_event_subscriptions WHERE pending IS NOT NULL) AS pending_batches, (SELECT COUNT(*) FROM mcp_event_subscriptions WHERE status='active' AND next_at<=@now)+(SELECT COUNT(*) FROM mcp_editor_event_subscriptions WHERE status='active' AND next_at<=@now) AS due_polls, (SELECT COUNT(*) FROM mcp_event_subscriptions WHERE status='paused')+(SELECT COUNT(*) FROM mcp_editor_event_subscriptions WHERE status='paused') AS paused_events, (SELECT COUNT(*) FROM mcp_event_subscriptions WHERE truncated!=0)+(SELECT COUNT(*) FROM mcp_editor_event_subscriptions WHERE truncated!=0) AS truncated_events, (SELECT COUNT(*) FROM mcp_channel_subscriptions)+(SELECT COUNT(*) FROM mcp_editor_channel_subscriptions) AS channel_subscriptions, (SELECT COUNT(*) FROM mcp_resource_subscriptions)+(SELECT COUNT(*) FROM mcp_editor_resource_subscriptions) AS resource_subscriptions",
    on: db,
    with: [sqlight.int(now)],
    expecting: {
      use event_subscriptions <- decode.field(0, decode.int)
      use pending_batches <- decode.field(1, decode.int)
      use due_polls <- decode.field(2, decode.int)
      use paused_events <- decode.field(3, decode.int)
      use truncated_events <- decode.field(4, decode.int)
      use channel_subscriptions <- decode.field(5, decode.int)
      use resource_subscriptions <- decode.field(6, decode.int)
      decode.success(ReleaseCountsRow(
        event_subscriptions:,
        pending_batches:,
        due_polls:,
        paused_events:,
        truncated_events:,
        channel_subscriptions:,
        resource_subscriptions:,
      ))
    },
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/remove.sql
pub fn remove(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  id id: String,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "DELETE FROM "
      <> identifier.sql(table)
      <> " WHERE id=@id AND session=@session RETURNING id",
    on: db,
    with: [sqlight.text(id), sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/remove_session.sql
pub fn remove_session(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "DELETE FROM "
      <> identifier.sql(table)
      <> " WHERE session=@session RETURNING id",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/resume.sql
pub fn resume(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  next_at next_at: Int,
  id id: String,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE "
      <> identifier.sql(table)
      <> " SET status='active',failures=0,detail=NULL,next_at=@next_at WHERE id=@id AND session=@session AND status='paused' RETURNING id",
    on: db,
    with: [sqlight.int(next_at), sqlight.text(id), sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/retry.sql
pub fn retry(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  failures failures: Int,
  next_at next_at: Int,
  detail detail: Option(String),
  id id: String,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE "
      <> identifier.sql(table)
      <> " SET failures=@failures,next_at=@next_at,detail=@detail WHERE id=@id AND session=@session AND status='active' RETURNING id",
    on: db,
    with: [
      sqlight.int(failures),
      sqlight.int(next_at),
      sqlight.nullable(sqlight.text, detail),
      sqlight.text(id),
      sqlight.text(session),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/sessions.sql
pub fn sessions(db db: sqlight.Connection) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT DISTINCT session FROM ( SELECT 'configured' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_event_subscriptions UNION ALL SELECT 'editor' AS source,id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at,filtered,filter,pending FROM mcp_editor_event_subscriptions ) AS subscriptions ORDER BY session LIMIT 4096",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/set_filter.sql
pub fn set_filter(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  filter filter: Option(String),
  id id: String,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE "
      <> identifier.sql(table)
      <> " SET filtered=1,filter=@filter WHERE id=@id AND session=@session RETURNING id",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, filter),
      sqlight.text(id),
      sqlight.text(session),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/unbind_moved.sql
pub fn unbind_moved(
  db db: sqlight.Connection,
  detail detail: String,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE mcp_editor_event_subscriptions SET fingerprint='',detail=CASE WHEN status='active' THEN @detail ELSE detail END WHERE session=@session RETURNING id",
    on: db,
    with: [sqlight.text(detail), sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/wait.sql
pub fn wait(
  db db: sqlight.Connection,
  table table: identifier.Identifier,
  detail detail: String,
  session session: String,
  server server: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE "
      <> identifier.sql(table)
      <> " SET detail=@detail WHERE session=@session AND server=@server AND status='active' AND fingerprint<>'' AND detail IS NOT @detail RETURNING id",
    on: db,
    with: [sqlight.text(detail), sqlight.text(session), sqlight.text(server)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}
