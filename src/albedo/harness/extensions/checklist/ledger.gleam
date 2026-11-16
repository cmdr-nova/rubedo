//// A session's checklist: short items the model or the person adds while
//// they work, which stay open until the model checks them off. Every row
//// belongs to one session, so the rows move with it to another daemon and
//// go when it is deleted.

import albedo/harness/sdk/storage
import albedo/text_scalars
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/result
import gleam/string
import sqlight

/// The tables the checklist extension creates.
pub const tables = ["checklist_items"]

/// The longest item text, in Unicode scalars.
pub const max_text = 500

/// How many open items one session may hold. Adding past it is refused, so
/// a runaway loop cannot grow the table or the stop reminder without bound.
pub const max_open = 50

/// How many checked items one session keeps. Checking one past it deletes
/// the oldest checked item, so with `max_open` a session holds at most 100
/// rows, which every transfer of it carries.
pub const max_done = 50

/// How many items one listing answers, open items first.
pub const page = 100

const schema =
  "
CREATE TABLE IF NOT EXISTS checklist_items (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  session TEXT NOT NULL,
  text TEXT NOT NULL CHECK(length(trim(text)) > 0),
  done INTEGER NOT NULL DEFAULT 0 CHECK(done IN (0, 1)),
  created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
);
CREATE INDEX IF NOT EXISTS checklist_items_session
  ON checklist_items(session, done, id);
"

pub type Item {
  Item(id: Int, session: String, text: String, done: Bool, created_at: String)
}

pub type Error {
  Invalid(String)
  NotFound
  Full
  Storage(String)
}

/// Creates the table and its index at install. Both statements are
/// idempotent, so a daemon that already has them changes nothing.
pub fn initialise(store: storage.Storage) -> Result(Nil, String) {
  storage.query(store, storage.exec(_, schema))
}

/// Deletes `session`'s items, inside the session delete's transaction.
pub fn forget(db: sqlight.Connection, session: String) -> Result(Nil, String) {
  storage.forget_session(db, ["checklist_items"], session)
}

/// Adds an open item to `session`'s checklist.
pub fn add(
  store: storage.Storage,
  session: String,
  text: String,
) -> Result(Item, Error) {
  let text = string.trim(text)
  use _ <- result.try(case text, text_scalars.length(text) > max_text {
    "", _ -> Error(Invalid("an item needs text"))
    _, True ->
      Error(Invalid(
        "an item is at most " <> int.to_string(max_text) <> " characters",
      ))
    _, False -> Ok(Nil)
  })
  storage.query(store, fn(db) {
    storage.transaction(db, fn() {
      use open <- result.try(storage.one(
        db,
        "SELECT count(*) FROM checklist_items WHERE session=? AND done=0",
        [sqlight.text(session)],
        decode.field(0, decode.int, decode.success),
        "count answered no row",
      ))
      case open >= max_open {
        True -> Ok(Error(Full))
        False ->
          storage.one(
            db,
            "INSERT INTO checklist_items(session, text) VALUES(?, ?) RETURNING "
              <> columns,
            [sqlight.text(session), sqlight.text(text)],
            item(),
            "insert answered no row",
          )
          |> result.map(Ok)
      }
    })
  })
  |> result.map_error(Storage)
  |> result.flatten
}

/// `session`'s items, open ones first, newest first within each, at most
/// `page` of them.
pub fn items(
  store: storage.Storage,
  session: String,
) -> Result(List(Item), Error) {
  storage.read(
    store,
    "SELECT "
      <> columns
      <> " FROM checklist_items WHERE session=? ORDER BY done, id DESC LIMIT ?",
    [sqlight.text(session), sqlight.int(page)],
    item(),
  )
  |> result.map_error(Storage)
}

/// `session`'s open items, oldest first: what the stop reminder lists.
/// `max_open` bounds them.
pub fn open(
  store: storage.Storage,
  session: String,
) -> Result(List(Item), Error) {
  storage.read(store, open_sql, [sqlight.text(session)], item())
  |> result.map_error(Storage)
}

/// `open`, read on `db`: an import's activation reads inside its own
/// transaction.
pub fn open_in(
  db: sqlight.Connection,
  session: String,
) -> Result(List(Item), String) {
  storage.rows(db, open_sql, [sqlight.text(session)], item())
}

/// Checks off item `id` of `session`, and deletes the session's oldest
/// checked items past `max_done` in the same transaction. An item of
/// another session is not found, so a model cannot close what it cannot
/// list.
pub fn check(
  store: storage.Storage,
  session: String,
  id: Int,
) -> Result(Item, Error) {
  storage.query(store, fn(db) {
    storage.transaction(db, fn() {
      use found <- result.try(storage.rows(
        db,
        "UPDATE checklist_items SET done=1 WHERE id=? AND session=? RETURNING "
          <> columns,
        [sqlight.int(id), sqlight.text(session)],
        item(),
      ))
      // The `(session, done, id)` index finds the newest kept checked item
      // and the few older ones past it: one check adds at most one.
      use _ <- result.try(
        storage.run(
          db,
          "DELETE FROM checklist_items WHERE session=?1 AND done=1 AND id < "
            <> "(SELECT id FROM checklist_items WHERE session=?1 AND done=1 "
            <> "ORDER BY id DESC LIMIT 1 OFFSET ?2)",
          [sqlight.text(session), sqlight.int(max_done - 1)],
        ),
      )
      Ok(found)
    })
  })
  |> result.map_error(Storage)
  |> result.try(fn(found) {
    case found {
      [checked, ..] -> Ok(checked)
      [] -> Error(NotFound)
    }
  })
}

pub fn to_json(item: Item) -> json.Json {
  json.object([
    #("id", json.int(item.id)),
    #("text", json.string(item.text)),
    #("done", json.bool(item.done)),
    #("created_at", json.string(item.created_at)),
  ])
}

const columns = "id, session, text, done, created_at"

const open_sql =
  "SELECT "
  <> columns
  <> " FROM checklist_items WHERE session=? AND done=0 ORDER BY id"

fn item() -> decode.Decoder(Item) {
  use id <- decode.field(0, decode.int)
  use session <- decode.field(1, decode.string)
  use text <- decode.field(2, decode.string)
  use done <- decode.field(3, decode.int)
  use created_at <- decode.field(4, decode.string)
  decode.success(Item(id, session, text, done == 1, created_at))
}
