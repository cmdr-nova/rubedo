import albedo/harness/sdk/sessions
import albedo/harness/sdk/storage
import albedo_clock
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import sqlight

pub type Error {
  NotFound
  Changed
  Invalid(String)
  Storage(String)
}

pub fn error_text(error: Error) -> String {
  case error {
    NotFound -> "schedule not found"
    Changed -> "schedule changed"
    Invalid(message) | Storage(message) -> message
  }
}

pub type Job {
  Job(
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

const schema =
  "
CREATE TABLE IF NOT EXISTS schedules (
 id INTEGER PRIMARY KEY AUTOINCREMENT,
 session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
 kind TEXT NOT NULL CHECK(kind IN ('recurring','heartbeat','once')),
 prompt TEXT NOT NULL,
 next_at INTEGER NOT NULL,
 every_seconds INTEGER,
 revision INTEGER NOT NULL DEFAULT 1,
 created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
 updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);
CREATE INDEX IF NOT EXISTS schedules_due ON schedules(next_at);
CREATE INDEX IF NOT EXISTS schedules_session ON schedules(session);
"

pub fn initialise(db: storage.Storage) -> Result(Nil, String) {
  storage.query(db, storage.exec(_, schema))
}

fn decoder() -> decode.Decoder(Job) {
  use id <- decode.field(0, decode.int)
  use session <- decode.field(1, decode.string)
  use kind <- decode.field(2, decode.string)
  use prompt <- decode.field(3, decode.string)
  use next_at <- decode.field(4, decode.int)
  use every <- decode.field(5, decode.optional(decode.int))
  use revision <- decode.field(6, decode.int)
  use created_at <- decode.field(7, decode.optional(decode.string))
  use updated_at <- decode.field(8, decode.optional(decode.string))
  decode.success(Job(
    id,
    session,
    kind,
    prompt,
    next_at,
    every,
    revision,
    created_at,
    updated_at,
  ))
}

const columns =
  "id,session,kind,prompt,next_at,every_seconds,revision,created_at,updated_at"

/// The session's jobs, soonest first, at most `limit` of them.
pub fn list(
  db: storage.Storage,
  session: String,
  limit: Int,
) -> Result(List(Job), String) {
  storage.read(
    db,
    "SELECT "
      <> columns
      <> " FROM schedules WHERE session=? ORDER BY next_at LIMIT ?",
    [sqlight.text(session), sqlight.int(limit)],
    decoder(),
  )
}

fn one(
  db: storage.Storage,
  sql: String,
  args: List(sqlight.Value),
  missing: Error,
) -> Result(Job, Error) {
  storage.query(db, fn(connection) {
    use rows <- result.try(
      storage.rows(connection, sql, args, decoder())
      |> result.map_error(Storage),
    )
    list.first(rows) |> result.replace_error(missing)
  })
}

pub fn get(
  db: storage.Storage,
  session: String,
  id: Int,
) -> Result(Job, Error) {
  one(
    db,
    "SELECT " <> columns <> " FROM schedules WHERE id=? AND session=?",
    [
      sqlight.int(id),
      sqlight.text(session),
    ],
    NotFound,
  )
}

/// Every job of `sessions`, oldest first.
pub fn for_sessions(
  db: storage.Storage,
  sessions: List(String),
) -> Result(List(Job), String) {
  storage.read(
    db,
    "SELECT "
      <> columns
      <> " FROM schedules WHERE session IN (SELECT value FROM json_each(?)) ORDER BY id",
    [sqlight.text(json.to_string(json.array(sessions, json.string)))],
    decoder(),
  )
}

/// The first 25 due jobs, leaving out sessions a transfer is still
/// importing. A page that holds an importing session's jobs is read again
/// without that session, so its jobs never crowd out others that are due.
pub fn due(db: storage.Storage, time: Int) -> Result(List(Job), String) {
  due_without(db, time, [])
}

fn due_without(
  db: storage.Storage,
  time: Int,
  skipped: List(String),
) -> Result(List(Job), String) {
  use jobs <- result.try(storage.read(
    db,
    "SELECT "
      <> columns
      <> " FROM schedules WHERE next_at<=? AND session NOT IN (SELECT value FROM json_each(?)) ORDER BY next_at LIMIT 25",
    [
      sqlight.int(time),
      sqlight.text(json.to_string(json.array(skipped, json.string))),
    ],
    decoder(),
  ))
  use importing <- result.try(sessions.importing(
    db,
    list.map(jobs, fn(job) { job.session }) |> list.unique,
  ))
  case set.is_empty(importing) {
    True -> Ok(jobs)
    False -> due_without(db, time, list.append(skipped, set.to_list(importing)))
  }
}

/// Validate text and repetition, plus a relative delay when supplied.
pub fn validate(
  kind: String,
  prompt: String,
  delay: Option(Int),
  every: Option(Int),
) -> Result(Nil, Error) {
  let valid_delay = case delay {
    None -> True
    Some(seconds) -> seconds >= 0 && seconds <= 31_536_000
  }
  use <- bool.guard(
    string.trim(prompt) == "" || string.byte_size(prompt) > 4096 || !valid_delay,
    Error(Invalid("prompt must be 1–4096 bytes and delay 0–31536000 seconds")),
  )
  case kind, every {
    "once", None -> Ok(Nil)
    "recurring", Some(seconds)
    | "heartbeat", Some(seconds)
      if seconds >= 60 && seconds <= 31_536_000
    -> Ok(Nil)
    _, _ -> Error(Invalid("invalid schedule repetition"))
  }
}

pub fn save(
  db: storage.Storage,
  session: String,
  id: Option(Int),
  kind: String,
  prompt: String,
  delay: Int,
  every: Option(Int),
) -> Result(Job, Error) {
  use _ <- result.try(validate(kind, prompt, Some(delay), every))
  let next = albedo_clock.system_seconds() + delay
  let args = [
    sqlight.text(kind),
    sqlight.text(prompt),
    sqlight.int(next),
    sqlight.nullable(sqlight.int, every),
  ]
  let #(sql, values) = case id {
    None -> #(
      "INSERT INTO schedules(session,kind,prompt,next_at,every_seconds,created_at,updated_at) VALUES(?,?,?,?,?,strftime('%Y-%m-%dT%H:%M:%fZ','now'),strftime('%Y-%m-%dT%H:%M:%fZ','now')) RETURNING "
        <> columns,
      [sqlight.text(session), ..args],
    )
    Some(id) -> #(
      "UPDATE schedules SET revision=revision+1,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now'),kind=?,prompt=?,next_at=?,every_seconds=? WHERE id=? AND session=? RETURNING "
        <> columns,
      list.append(args, [sqlight.int(id), sqlight.text(session)]),
    )
  }
  one(db, sql, values, NotFound)
}

pub fn delete(
  db: storage.Storage,
  session: String,
  id: Int,
) -> Result(Bool, String) {
  storage.query(db, fn(connection) {
    storage.rows(
      connection,
      "DELETE FROM schedules WHERE id=? AND session=? RETURNING 1",
      [sqlight.int(id), sqlight.text(session)],
      decode.dynamic,
    )
  })
  |> result.map(fn(found) { !list.is_empty(found) })
}

/// Advance only the occurrence actually delivered. Downtime skips missed intervals.
pub fn advance(
  db: storage.Storage,
  job: Job,
  time: Int,
) -> Result(Nil, String) {
  storage.query(db, advance_in(_, job, time)) |> result.replace(Nil)
}

/// `advance` in the caller's transaction: False when another caller already
/// advanced or changed this occurrence.
pub fn advance_in(
  connection: sqlight.Connection,
  job: Job,
  time: Int,
) -> Result(Bool, String) {
  let key = [
    sqlight.int(job.id),
    sqlight.int(job.next_at),
    sqlight.int(job.revision),
  ]
  let #(sql, args) = case job.every {
    None -> #(
      "DELETE FROM schedules WHERE id=? AND next_at=? AND revision=?",
      key,
    )
    Some(seconds) -> {
      let elapsed = int.max(time - job.next_at, 0)
      let next = job.next_at + { elapsed / seconds + 1 } * seconds
      #(
        "UPDATE schedules SET revision=revision+1,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now'),next_at=? WHERE id=? AND next_at=? AND revision=?",
        [sqlight.int(next), ..key],
      )
    }
  }
  storage.rows(
    connection,
    sql <> " RETURNING id",
    args,
    decode.field(0, decode.int, decode.success),
  )
  |> result.map(fn(rows) { rows != [] })
}

pub fn to_json(job: Job) -> json.Json {
  json.object([
    #("id", json.int(job.id)),
    #("kind", json.string(job.kind)),
    #("prompt", json.string(job.prompt)),
    #("next_at", json.int(job.next_at)),
    #("every_seconds", json.nullable(job.every, json.int)),
  ])
}

pub fn find(db: storage.Storage, id: Int) -> Result(Job, Error) {
  one(
    db,
    "SELECT " <> columns <> " FROM schedules WHERE id=?",
    [
      sqlight.int(id),
    ],
    NotFound,
  )
}

pub fn page(
  db: storage.Storage,
  session: String,
  after: Int,
  limit: Int,
) -> Result(List(Job), String) {
  storage.read(
    db,
    "SELECT "
      <> columns
      <> " FROM schedules WHERE session=? AND id>? ORDER BY id LIMIT ?",
    [sqlight.text(session), sqlight.int(after), sqlight.int(limit)],
    decoder(),
  )
}

pub fn update_observed(
  db: storage.Storage,
  candidate: Job,
) -> Result(Job, Error) {
  use _ <- result.try(validate(
    candidate.kind,
    candidate.prompt,
    None,
    candidate.every,
  ))
  one(
    db,
    "UPDATE schedules SET kind=?,prompt=?,next_at=?,every_seconds=?,revision=revision+1,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE id=? AND revision=? RETURNING "
      <> columns,
    [
      sqlight.text(candidate.kind),
      sqlight.text(candidate.prompt),
      sqlight.int(candidate.next_at),
      sqlight.nullable(sqlight.int, candidate.every),
      sqlight.int(candidate.id),
      sqlight.int(candidate.revision),
    ],
    Changed,
  )
}

pub fn delete_observed(
  db: storage.Storage,
  id: Int,
  revision: Int,
) -> Result(Job, Error) {
  one(
    db,
    "DELETE FROM schedules WHERE id=? AND revision=? RETURNING " <> columns,
    [sqlight.int(id), sqlight.int(revision)],
    Changed,
  )
}
