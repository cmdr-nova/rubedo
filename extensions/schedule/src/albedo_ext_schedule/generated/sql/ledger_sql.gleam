import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_schedule/ledger/sql/create.sql
///   src/albedo_ext_schedule/ledger/sql/delete_observed.sql
///   src/albedo_ext_schedule/ledger/sql/due.sql
///   src/albedo_ext_schedule/ledger/sql/find.sql
///   src/albedo_ext_schedule/ledger/sql/for_sessions.sql
///   src/albedo_ext_schedule/ledger/sql/get.sql
///   src/albedo_ext_schedule/ledger/sql/list.sql
///   src/albedo_ext_schedule/ledger/sql/page.sql
///   src/albedo_ext_schedule/ledger/sql/reschedule.sql
///   src/albedo_ext_schedule/ledger/sql/update_observed.sql
pub type JobRow {
  JobRow(
    id: Int,
    session: String,
    kind: String,
    prompt: String,
    next_at: Int,
    every: Option(Int),
    revision: Int,
    created_at: Option(String),
    updated_at: Option(String),
  )
}

fn job_row_decoder() -> decode.Decoder(JobRow) {
  use id <- decode.field(0, decode.int)
  use session <- decode.field(1, decode.string)
  use kind <- decode.field(2, decode.string)
  use prompt <- decode.field(3, decode.string)
  use next_at <- decode.field(4, decode.int)
  use every <- decode.field(5, decode.optional(decode.int))
  use revision <- decode.field(6, decode.int)
  use created_at <- decode.field(7, decode.optional(decode.string))
  use updated_at <- decode.field(8, decode.optional(decode.string))
  decode.success(JobRow(
    id:,
    session:,
    kind:,
    prompt:,
    next_at:,
    every:,
    revision:,
    created_at:,
    updated_at:,
  ))
}

/// Generated from src/albedo_ext_schedule/ledger/sql/advance_occurrence.sql
pub fn advance_occurrence(
  db db: sqlight.Connection,
  next_at next_at: Int,
  id id: Int,
  due_at due_at: Int,
  revision revision: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "UPDATE schedules SET revision=revision+1,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now'),next_at=@next_at WHERE id=@id AND next_at=@due_at AND revision=@revision RETURNING id",
    on: db,
    with: [
      sqlight.int(next_at),
      sqlight.int(id),
      sqlight.int(due_at),
      sqlight.int(revision),
    ],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_schedule/ledger/sql/complete_occurrence.sql
pub fn complete_occurrence(
  db db: sqlight.Connection,
  id id: Int,
  due_at due_at: Int,
  revision revision: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "DELETE FROM schedules WHERE id=@id AND next_at=@due_at AND revision=@revision RETURNING id",
    on: db,
    with: [sqlight.int(id), sqlight.int(due_at), sqlight.int(revision)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_schedule/ledger/sql/create.sql
pub fn create(
  db db: sqlight.Connection,
  session session: String,
  kind kind: String,
  prompt prompt: String,
  next_at next_at: Int,
  every every: Option(Int),
) -> Result(List(JobRow), String) {
  albedo_sqlite.rows(
    "INSERT INTO schedules(session,kind,prompt,next_at,every_seconds,created_at,updated_at) VALUES(@session,@kind,@prompt,@next_at,@every,strftime('%Y-%m-%dT%H:%M:%fZ','now'),strftime('%Y-%m-%dT%H:%M:%fZ','now')) RETURNING id,session,kind,prompt,next_at,every_seconds AS every,revision,created_at AS created_at,updated_at AS updated_at",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(kind),
      sqlight.text(prompt),
      sqlight.int(next_at),
      sqlight.nullable(sqlight.int, every),
    ],
    expecting: job_row_decoder(),
  )
}

/// Generated from src/albedo_ext_schedule/ledger/sql/delete.sql
pub fn delete(
  db db: sqlight.Connection,
  id id: Int,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "DELETE FROM schedules WHERE id=@id AND session=@session RETURNING CAST(1 AS INTEGER) AS \"present!\"",
    on: db,
    with: [sqlight.int(id), sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_schedule/ledger/sql/delete_observed.sql
pub fn delete_observed(
  db db: sqlight.Connection,
  id id: Int,
  revision revision: Int,
) -> Result(List(JobRow), String) {
  albedo_sqlite.rows(
    "DELETE FROM schedules WHERE id=@id AND revision=@revision RETURNING id,session,kind,prompt,next_at,every_seconds AS every,revision,created_at AS created_at,updated_at AS updated_at",
    on: db,
    with: [sqlight.int(id), sqlight.int(revision)],
    expecting: job_row_decoder(),
  )
}

/// Generated from src/albedo_ext_schedule/ledger/sql/due.sql
pub fn due(
  db db: sqlight.Connection,
  time time: Int,
) -> Result(List(JobRow), String) {
  albedo_sqlite.rows(
    "SELECT id,session,kind,prompt,next_at,every_seconds AS every,revision,created_at AS created_at,updated_at AS updated_at FROM schedules WHERE next_at<=@time ORDER BY next_at",
    on: db,
    with: [sqlight.int(time)],
    expecting: job_row_decoder(),
  )
}

/// Generated from src/albedo_ext_schedule/ledger/sql/find.sql
pub fn find(
  db db: sqlight.Connection,
  id id: Int,
) -> Result(List(JobRow), String) {
  albedo_sqlite.rows(
    "SELECT id,session,kind,prompt,next_at,every_seconds AS every,revision,created_at AS created_at,updated_at AS updated_at FROM schedules WHERE id=@id",
    on: db,
    with: [sqlight.int(id)],
    expecting: job_row_decoder(),
  )
}

/// Generated from src/albedo_ext_schedule/ledger/sql/for_sessions.sql
pub fn for_sessions(
  db db: sqlight.Connection,
  sessions_json sessions_json: String,
) -> Result(List(JobRow), String) {
  albedo_sqlite.rows(
    "SELECT id,session,kind,prompt,next_at,every_seconds AS every,revision,created_at AS created_at,updated_at AS updated_at FROM schedules WHERE session IN (SELECT value FROM json_each(@sessions_json)) ORDER BY id",
    on: db,
    with: [sqlight.text(sessions_json)],
    expecting: job_row_decoder(),
  )
}

/// Generated from src/albedo_ext_schedule/ledger/sql/get.sql
pub fn get(
  db db: sqlight.Connection,
  id id: Int,
  session session: String,
) -> Result(List(JobRow), String) {
  albedo_sqlite.rows(
    "SELECT id,session,kind,prompt,next_at,every_seconds AS every,revision,created_at AS created_at,updated_at AS updated_at FROM schedules WHERE id=@id AND session=@session",
    on: db,
    with: [sqlight.int(id), sqlight.text(session)],
    expecting: job_row_decoder(),
  )
}

/// Generated from src/albedo_ext_schedule/ledger/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_schedule/ledger/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS schedules (\n id INTEGER PRIMARY KEY AUTOINCREMENT,\n session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n kind TEXT NOT NULL CHECK(kind IN ('recurring','heartbeat','once')),\n prompt TEXT NOT NULL,\n next_at INTEGER NOT NULL,\n every_seconds INTEGER,\n revision INTEGER NOT NULL DEFAULT 1,\n created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),\n updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))\n);\nCREATE INDEX IF NOT EXISTS schedules_due ON schedules(next_at);\nCREATE INDEX IF NOT EXISTS schedules_session ON schedules(session);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_schedule/ledger/sql/list.sql
pub fn list(
  db db: sqlight.Connection,
  session session: String,
  limit limit: Int,
) -> Result(List(JobRow), String) {
  albedo_sqlite.rows(
    "SELECT id,session,kind,prompt,next_at,every_seconds AS every,revision,created_at AS created_at,updated_at AS updated_at FROM schedules WHERE session=@session ORDER BY next_at LIMIT @limit",
    on: db,
    with: [sqlight.text(session), sqlight.int(limit)],
    expecting: job_row_decoder(),
  )
}

/// Generated from src/albedo_ext_schedule/ledger/sql/page.sql
pub fn page(
  db db: sqlight.Connection,
  session session: String,
  after after: Int,
  limit limit: Int,
) -> Result(List(JobRow), String) {
  albedo_sqlite.rows(
    "SELECT id,session,kind,prompt,next_at,every_seconds AS every,revision,created_at AS created_at,updated_at AS updated_at FROM schedules WHERE session=@session AND id>@after ORDER BY id LIMIT @limit",
    on: db,
    with: [sqlight.text(session), sqlight.int(after), sqlight.int(limit)],
    expecting: job_row_decoder(),
  )
}

/// Generated from src/albedo_ext_schedule/ledger/sql/release_counts.sql
pub type ReleaseCountsRow {
  ReleaseCountsRow(due_jobs: Int, future_jobs: Int)
}

/// Generated from src/albedo_ext_schedule/ledger/sql/release_counts.sql
pub fn release_counts(
  db db: sqlight.Connection,
  now now: Int,
) -> Result(List(ReleaseCountsRow), String) {
  albedo_sqlite.rows(
    "SELECT (SELECT COUNT(*) FROM schedules WHERE next_at<=@now) AS due_jobs, (SELECT COUNT(*) FROM schedules WHERE next_at>@now) AS future_jobs",
    on: db,
    with: [sqlight.int(now)],
    expecting: {
      use due_jobs <- decode.field(0, decode.int)
      use future_jobs <- decode.field(1, decode.int)
      decode.success(ReleaseCountsRow(due_jobs:, future_jobs:))
    },
  )
}

/// Generated from src/albedo_ext_schedule/ledger/sql/reschedule.sql
pub fn reschedule(
  db db: sqlight.Connection,
  kind kind: String,
  prompt prompt: String,
  next_at next_at: Int,
  every every: Option(Int),
  id id: Int,
  session session: String,
) -> Result(List(JobRow), String) {
  albedo_sqlite.rows(
    "UPDATE schedules SET revision=revision+1,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now'),kind=@kind,prompt=@prompt,next_at=@next_at,every_seconds=@every WHERE id=@id AND session=@session RETURNING id,session,kind,prompt,next_at,every_seconds AS every,revision,created_at AS created_at,updated_at AS updated_at",
    on: db,
    with: [
      sqlight.text(kind),
      sqlight.text(prompt),
      sqlight.int(next_at),
      sqlight.nullable(sqlight.int, every),
      sqlight.int(id),
      sqlight.text(session),
    ],
    expecting: job_row_decoder(),
  )
}

/// Generated from src/albedo_ext_schedule/ledger/sql/update_observed.sql
pub fn update_observed(
  db db: sqlight.Connection,
  kind kind: String,
  prompt prompt: String,
  next_at next_at: Int,
  every every: Option(Int),
  id id: Int,
  revision revision: Int,
) -> Result(List(JobRow), String) {
  albedo_sqlite.rows(
    "UPDATE schedules SET kind=@kind,prompt=@prompt,next_at=@next_at,every_seconds=@every,revision=revision+1,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE id=@id AND revision=@revision RETURNING id,session,kind,prompt,next_at,every_seconds AS every,revision,created_at AS created_at,updated_at AS updated_at",
    on: db,
    with: [
      sqlight.text(kind),
      sqlight.text(prompt),
      sqlight.int(next_at),
      sqlight.nullable(sqlight.int, every),
      sqlight.int(id),
      sqlight.int(revision),
    ],
    expecting: job_row_decoder(),
  )
}
