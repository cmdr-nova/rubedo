import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_mcp/events/sql/due_pairs.sql
pub type DuePairRow {
  DuePairRow(session: String, server: String)
}

/// Shared return type for queries in this directory:
///   src/albedo_ext_mcp/events/sql/identity.sql
///   src/albedo_ext_mcp/events/sql/insert.sql
///   src/albedo_ext_mcp/events/sql/list.sql
///   src/albedo_ext_mcp/events/sql/owned.sql
///   src/albedo_ext_mcp/events/sql/polling.sql
///   src/albedo_ext_mcp/events/sql/resume.sql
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
  )
}

fn due_pair_row_decoder() -> decode.Decoder(DuePairRow) {
  use session <- decode.field(0, decode.string)
  use server <- decode.field(1, decode.string)
  decode.success(DuePairRow(session:, server:))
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
  ))
}

/// Generated from src/albedo_ext_mcp/events/sql/advance.sql
pub fn advance(
  db db: sqlight.Connection,
  cursor cursor: Option(String),
  next_at next_at: Int,
  truncated truncated: Int,
  seen seen: String,
  seen_bytes seen_bytes: Int,
  id id: String,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE mcp_event_subscriptions SET cursor=@cursor,next_at=@next_at,failures=0,detail=NULL,truncated=@truncated,seen=@seen,seen_bytes=@seen_bytes WHERE id=@id AND session=@session RETURNING id",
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

/// Generated from src/albedo_ext_mcp/events/sql/due_pairs.sql
pub fn due_pairs(
  db db: sqlight.Connection,
  now now: Int,
) -> Result(List(DuePairRow), String) {
  albedo_sqlite.rows(
    "SELECT DISTINCT session AS session,server AS server FROM mcp_event_subscriptions WHERE status='active' AND next_at<=@now ORDER BY session,server LIMIT 4096",
    on: db,
    with: [sqlight.int(now)],
    expecting: due_pair_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/identity.sql
pub fn identity(
  db db: sqlight.Connection,
  session session: String,
  server server: String,
  name name: String,
  arguments arguments: String,
) -> Result(List(SubscriptionRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id,session AS session,server AS server,fingerprint AS fingerprint,name AS name,arguments AS arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at FROM mcp_event_subscriptions WHERE session=@session AND server=@server AND name=@name AND arguments=@arguments",
    on: db,
    with: [
      sqlight.text(session),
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
      "CREATE TABLE IF NOT EXISTS mcp_event_subscriptions (\n id TEXT PRIMARY KEY,\n session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n server TEXT NOT NULL,\n fingerprint TEXT NOT NULL,\n name TEXT NOT NULL,\n arguments TEXT NOT NULL,\n cursor TEXT,\n max_age_ms INTEGER,\n next_at INTEGER NOT NULL,\n failures INTEGER NOT NULL DEFAULT 0 CHECK(failures >= 0),\n status TEXT NOT NULL DEFAULT 'active' CHECK(status IN ('active','paused')),\n detail TEXT,\n truncated INTEGER NOT NULL DEFAULT 0 CHECK(truncated IN (0,1)),\n seen TEXT NOT NULL DEFAULT '[]',\n seen_bytes INTEGER NOT NULL DEFAULT 2 CHECK(seen_bytes >= 0),\n created_at INTEGER NOT NULL\n);\nCREATE INDEX IF NOT EXISTS mcp_event_subscriptions_session ON mcp_event_subscriptions(session);\nCREATE INDEX IF NOT EXISTS mcp_event_subscriptions_due ON mcp_event_subscriptions(status,next_at);\nCREATE TRIGGER IF NOT EXISTS mcp_event_subscriptions_capacity\nBEFORE INSERT ON mcp_event_subscriptions\nWHEN (SELECT count(*) FROM mcp_event_subscriptions) >= 4096\n  OR (SELECT count(*) FROM mcp_event_subscriptions WHERE session=NEW.session) >= 1024\nBEGIN\n SELECT RAISE(ABORT, 'MCP Events stored subscription capacity exceeded');\nEND;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/insert.sql
pub fn insert(
  db db: sqlight.Connection,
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
) -> Result(List(SubscriptionRow), String) {
  albedo_sqlite.rows(
    "INSERT INTO mcp_event_subscriptions(id,session,server,fingerprint,name,arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at) SELECT @id,@session,@server,@fingerprint,@name,@arguments,@cursor,@max_age_ms,@next_at,0,'active',NULL,@truncated,'[]',2,@created_at WHERE (SELECT count(*) FROM mcp_event_subscriptions WHERE session=@session) < @per_session AND (SELECT count(*) FROM mcp_event_subscriptions) < @overall RETURNING id AS id,session AS session,server AS server,fingerprint AS fingerprint,name AS name,arguments AS arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at",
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
    expecting: subscription_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/list.sql
pub fn list(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(SubscriptionRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id,session AS session,server AS server,fingerprint AS fingerprint,name AS name,arguments AS arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at FROM mcp_event_subscriptions WHERE session=@session ORDER BY created_at,id LIMIT 1024",
    on: db,
    with: [sqlight.text(session)],
    expecting: subscription_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/owned.sql
pub fn owned(
  db db: sqlight.Connection,
  id id: String,
  session session: String,
) -> Result(List(SubscriptionRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id,session AS session,server AS server,fingerprint AS fingerprint,name AS name,arguments AS arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at FROM mcp_event_subscriptions WHERE id=@id AND session=@session",
    on: db,
    with: [sqlight.text(id), sqlight.text(session)],
    expecting: subscription_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/pause.sql
pub fn pause(
  db db: sqlight.Connection,
  failures failures: Int,
  next_at next_at: Int,
  detail detail: Option(String),
  id id: String,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE mcp_event_subscriptions SET status='paused',failures=@failures,next_at=@next_at,detail=@detail WHERE id=@id AND session=@session RETURNING id",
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
  server server: String,
) -> Result(List(SubscriptionRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id,session AS session,server AS server,fingerprint AS fingerprint,name AS name,arguments AS arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at FROM mcp_event_subscriptions WHERE session=@session AND server=@server AND status='active' ORDER BY created_at,id LIMIT 1024",
    on: db,
    with: [sqlight.text(session), sqlight.text(server)],
    expecting: subscription_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/remove.sql
pub fn remove(
  db db: sqlight.Connection,
  id id: String,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "DELETE FROM mcp_event_subscriptions WHERE id=@id AND session=@session RETURNING id",
    on: db,
    with: [sqlight.text(id), sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/remove_session.sql
pub fn remove_session(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "DELETE FROM mcp_event_subscriptions WHERE session=@session RETURNING id",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/resume.sql
pub fn resume(
  db db: sqlight.Connection,
  next_at next_at: Int,
  id id: String,
  session session: String,
) -> Result(List(SubscriptionRow), String) {
  albedo_sqlite.rows(
    "UPDATE mcp_event_subscriptions SET status='active',failures=0,detail=NULL,next_at=@next_at WHERE id=@id AND session=@session AND status='paused' RETURNING id AS id,session AS session,server AS server,fingerprint AS fingerprint,name AS name,arguments AS arguments,cursor,max_age_ms,next_at,failures,status,detail,truncated,seen,seen_bytes,created_at",
    on: db,
    with: [sqlight.int(next_at), sqlight.text(id), sqlight.text(session)],
    expecting: subscription_row_decoder(),
  )
}

/// Generated from src/albedo_ext_mcp/events/sql/retry.sql
pub fn retry(
  db db: sqlight.Connection,
  failures failures: Int,
  next_at next_at: Int,
  detail detail: Option(String),
  id id: String,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE mcp_event_subscriptions SET failures=@failures,next_at=@next_at,detail=@detail WHERE id=@id AND session=@session AND status='active' RETURNING id",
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
    "SELECT DISTINCT session FROM mcp_event_subscriptions ORDER BY session LIMIT 4096",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}
