import albedo_sdk/links
import albedo_sdk/storage
import albedo_sdk/worktree.{type Origins}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub type Status {
  Open
  Active
  Blocked
  Done
  Cancelled
}

pub type Item {
  Item(
    id: Int,
    title: String,
    notes: String,
    status: Status,
    parent: Option(Int),
    session: Option(String),
    run: Option(String),
    revision: Int,
    /// Where the item was filed: this workspace, or one linked with it.
    workspace: String,
    created_at: String,
    updated_at: String,
  )
}

pub type Error {
  Invalid(String)
  NotFound
  Conflict
  Storage(String)
}

const schema =
  "
CREATE TABLE IF NOT EXISTS work (
 id INTEGER PRIMARY KEY AUTOINCREMENT,
 title TEXT NOT NULL CHECK(length(trim(title)) > 0),
 notes TEXT NOT NULL DEFAULT '',
 status TEXT NOT NULL DEFAULT 'open' CHECK(status IN ('open','active','blocked','done','cancelled')),
 parent INTEGER REFERENCES work(id),
 session TEXT,
 run TEXT CHECK(run IS NULL OR session IS NOT NULL),
 cwd TEXT NOT NULL DEFAULT '__albedo_legacy__',
 revision INTEGER NOT NULL DEFAULT 1,
 created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
 updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);
CREATE INDEX IF NOT EXISTS work_parent ON work(parent);
CREATE INDEX IF NOT EXISTS work_session ON work(session);
"

const columns =
  "id,title,notes,status,parent,session,run,revision,cwd,created_at,updated_at"

const legacy_cwd = "__albedo_legacy__"

pub fn reattribute_workspace(
  db: sqlight.Connection,
  from_workspace: String,
  from_path: String,
  to_origin: String,
) -> Result(Nil, String) {
  use tables <- result.try(storage.rows(
    db,
    "SELECT 1 FROM sqlite_master WHERE type='table' AND name='work'",
    [],
    decode.field(0, decode.int, decode.success),
  ))
  case tables {
    [] -> Ok(Nil)
    _ ->
      storage.run(db, "UPDATE work SET cwd=? WHERE cwd=? OR cwd=?", [
        sqlight.text(to_origin),
        sqlight.text(from_workspace),
        sqlight.text(from_path),
      ])
  }
}

fn valid_cwd(cwd: String) -> Result(Nil, Error) {
  case cwd == legacy_cwd || cwd == "" {
    True -> Error(Invalid("reserved or empty cwd"))
    False -> Ok(Nil)
  }
}

pub fn status_name(status: Status) -> String {
  case status {
    Open -> "open"
    Active -> "active"
    Blocked -> "blocked"
    Done -> "done"
    Cancelled -> "cancelled"
  }
}

pub fn parse_status(name: String) -> Result(Status, Error) {
  case name {
    "open" -> Ok(Open)
    "active" -> Ok(Active)
    "blocked" -> Ok(Blocked)
    "done" -> Ok(Done)
    "cancelled" -> Ok(Cancelled)
    _ ->
      Error(Invalid(
        "unknown work status "
        <> name
        <> "; use open, active, blocked, done, or cancelled",
      ))
  }
}

fn status_decoder() -> decode.Decoder(Status) {
  use value <- decode.then(decode.string)
  case parse_status(value) {
    Ok(status) -> decode.success(status)
    Error(_) -> decode.failure(Open, "work status")
  }
}

fn decoder() -> decode.Decoder(Item) {
  use id <- decode.field(0, decode.int)
  use title <- decode.field(1, decode.string)
  use notes <- decode.field(2, decode.string)
  use status <- decode.field(3, status_decoder())
  use parent <- decode.field(4, decode.optional(decode.int))
  use session <- decode.field(5, decode.optional(decode.string))
  use run <- decode.field(6, decode.optional(decode.string))
  use revision <- decode.field(7, decode.int)
  use workspace <- decode.field(8, decode.string)
  use created_at <- decode.field(9, decode.string)
  use updated_at <- decode.field(10, decode.string)
  decode.success(Item(
    id,
    title,
    notes,
    status,
    parent,
    session,
    run,
    revision,
    workspace,
    created_at,
    updated_at,
  ))
}

fn rows(
  db: sqlight.Connection,
  sql: String,
  args: List(sqlight.Value),
) -> Result(List(Item), Error) {
  storage.rows(db, sql, args, decoder()) |> result.map_error(Storage)
}

fn scope(
  db: sqlight.Connection,
  origins: Origins,
  cwd: String,
) -> Result(#(String, List(sqlight.Value)), Error) {
  let group = links.members(db, origins, cwd)
  let marks = list.map(group, fn(_) { "?" }) |> string.join(",")
  Ok(#("cwd IN (" <> marks <> ")", list.map(group, sqlight.text)))
}

fn find(
  db: sqlight.Connection,
  origins: Origins,
  cwd: String,
  id: Int,
) -> Result(List(Item), Error) {
  use #(within, group) <- result.try(scope(db, origins, cwd))
  rows(
    db,
    "SELECT " <> columns <> " FROM work WHERE " <> within <> " AND id=?",
    list.append(group, [sqlight.int(id)]),
  )
}

fn one(items: List(Item)) -> Result(Item, Error) {
  items |> list.first |> result.replace_error(NotFound)
}

fn one_or_conflict(items: List(Item)) -> Result(Item, Error) {
  items |> list.first |> result.replace_error(Conflict)
}

/// Keyset pagination. No unbounded ledger dumps into a model context.
pub fn list(
  store: storage.Storage,
  origins: Origins,
  cwd: String,
  after: Int,
  limit: Int,
) -> Result(List(Item), Error) {
  use _ <- result.try(valid_cwd(cwd))
  case after < 0 || limit < 1 || limit > 200 {
    True -> Error(Invalid("after >= 0 and 1 <= limit <= 200 required"))
    False ->
      storage.query(store, fn(db) {
        use #(within, group) <- result.try(scope(db, origins, cwd))
        rows(
          db,
          "SELECT "
            <> columns
            <> " FROM work WHERE "
            <> within
            <> " AND id > ? ORDER BY id LIMIT ?",
          list.append(group, [sqlight.int(after), sqlight.int(limit)]),
        )
      })
  }
}

pub fn get(
  store: storage.Storage,
  origins: Origins,
  cwd: String,
  id: Int,
) -> Result(Item, Error) {
  use _ <- result.try(valid_cwd(cwd))
  storage.query(store, find(_, origins, cwd, id)) |> result.try(one)
}

pub fn create(
  store: storage.Storage,
  origins: Origins,
  cwd: String,
  title: String,
  notes: String,
  parent: Option(Int),
) -> Result(Item, Error) {
  create_assigned(store, origins, cwd, title, notes, parent, None, None)
}

pub fn create_assigned(
  store: storage.Storage,
  origins: Origins,
  cwd: String,
  title: String,
  notes: String,
  parent: Option(Int),
  session: Option(String),
  run: Option(String),
) -> Result(Item, Error) {
  use _ <- result.try(valid_cwd(cwd))
  use _ <- result.try(validate(title, notes, session, run))
  storage.query(store, fn(db) {
    use _ <- result.try(case parent {
      None -> Ok(Nil)
      Some(parent_id) ->
        find(db, origins, cwd, parent_id)
        |> result.try(one)
        |> result.replace(Nil)
    })
    rows(
      db,
      "INSERT INTO work(cwd,title,notes,parent,session,run) VALUES(?,?,?,?,?,?) RETURNING "
        <> columns,
      [
        sqlight.text(cwd),
        sqlight.text(title),
        sqlight.text(notes),
        sqlight.nullable(sqlight.int, parent),
        sqlight.nullable(sqlight.text, session),
        sqlight.nullable(sqlight.text, run),
      ],
    )
  })
  |> result.try(one)
}

pub fn update(
  store: storage.Storage,
  origins: Origins,
  cwd: String,
  item: Item,
) -> Result(Item, Error) {
  use _ <- result.try(valid_cwd(cwd))
  use _ <- result.try(validate(item.title, item.notes, item.session, item.run))
  storage.query(store, fn(db) {
    use existing <- result.try(find(db, origins, cwd, item.id))
    case existing {
      [] -> Error(NotFound)
      [current, ..] if current.parent != item.parent ->
        Error(Invalid("parent cannot change"))
      [current, ..] -> {
        use changed <- result.try(
          rows(
            db,
            "UPDATE work SET title=?,notes=?,status=?,session=?,run=?,revision=revision+1,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE cwd=? AND id=? AND revision=? RETURNING "
              <> columns,
            [
              sqlight.text(item.title),
              sqlight.text(item.notes),
              sqlight.text(status_name(item.status)),
              sqlight.nullable(sqlight.text, item.session),
              sqlight.nullable(sqlight.text, item.run),
              sqlight.text(current.workspace),
              sqlight.int(item.id),
              sqlight.int(item.revision),
            ],
          ),
        )
        one_or_conflict(changed)
      }
    }
  })
}

/// Remove one item at the revision the caller last saw. An item with children
/// stays: its sub-items would lose their parent.
pub fn delete(
  store: storage.Storage,
  origins: Origins,
  cwd: String,
  id: Int,
  revision: Int,
) -> Result(Item, Error) {
  use _ <- result.try(valid_cwd(cwd))
  storage.query(store, fn(db) {
    use existing <- result.try(find(db, origins, cwd, id))
    use children <- result.try(
      rows(db, "SELECT " <> columns <> " FROM work WHERE parent=? LIMIT 1", [
        sqlight.int(id),
      ]),
    )
    case existing, children {
      [], _ -> Error(NotFound)
      _, [_, ..] -> Error(Invalid("remove its sub-items first"))
      [current, ..], [] if current.revision != revision -> Error(Conflict)
      [current, ..], [] ->
        rows(
          db,
          "DELETE FROM work WHERE cwd=? AND id=? AND revision=? RETURNING "
            <> columns,
          [
            sqlight.text(current.workspace),
            sqlight.int(id),
            sqlight.int(revision),
          ],
        )
        |> result.try(one_or_conflict)
    }
  })
}

fn validate(
  title: String,
  notes: String,
  session: Option(a),
  run: Option(b),
) -> Result(Nil, Error) {
  case
    string.trim(title) == ""
    || string.byte_size(title) > 4096
    || string.byte_size(notes) > 32_768
  {
    True ->
      Error(Invalid(
        "title must be nonempty and <= 4096 bytes; notes <= 32768 bytes",
      ))
    False ->
      case session, run {
        None, Some(_) -> Error(Invalid("a run requires a session"))
        _, _ -> Ok(Nil)
      }
  }
}

pub fn to_json(item: Item) -> json.Json {
  json.object([
    #("id", json.int(item.id)),
    #("title", json.string(item.title)),
    #("notes", json.string(item.notes)),
    #("status", json.string(status_name(item.status))),
    #("parent", json.nullable(item.parent, json.int)),
    #("session", json.nullable(item.session, json.string)),
    #("run", json.nullable(item.run, json.string)),
    #("revision", json.int(item.revision)),
    #("workspace", json.string(item.workspace)),
  ])
}

/// The table work keeps: every work item.
pub const tables = ["work"]

pub fn initialise(store: storage.Storage) -> Result(Nil, String) {
  storage.query(store, storage.exec(_, schema))
}

/// Removes the session's items inside the deletion transaction. Children
/// assigned elsewhere or unassigned remain in their workspace as root items.
pub fn forget_session(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use _ <- result.try(
    storage.run(
      db,
      "UPDATE work SET parent=NULL,revision=revision+1,updated_at=strftime('%Y-%m-%dT%H:%M:%fZ','now') WHERE parent IN (SELECT id FROM work WHERE session=?1) AND session IS NOT ?1",
      [sqlight.text(session)],
    ),
  )
  storage.forget_session(db, ["work"], session)
}

/// The sidebar reads only the twelve active records it can display.
pub fn active(
  store: storage.Storage,
  origins: Origins,
  cwd: String,
) -> Result(List(Item), Error) {
  use _ <- result.try(valid_cwd(cwd))
  storage.snapshot(store, fn(db) {
    use #(within, group) <- result.try(scope(db, origins, cwd))
    rows(
      db,
      "SELECT "
        <> columns
        <> " FROM work WHERE "
        <> within
        <> " AND status='active' ORDER BY id LIMIT 12",
      group,
    )
  })
}
