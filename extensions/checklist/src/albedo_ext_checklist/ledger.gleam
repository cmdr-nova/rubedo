//// A session's checklist: short items the model or the person adds while
//// they work, which stay open until the model checks them off. Every row
//// belongs to one session, so the rows move with it to another daemon and
//// go when it is deleted.

import albedo_bytes/scalars
import albedo_ext_checklist/generated/sql/ledger_sql
import albedo_sdk/storage
import albedo_sqlite
import gleam/bool
import gleam/int
import gleam/json
import gleam/list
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
const page = 100

pub type Item {
  Item(id: Int, session: String, text: String, done: Bool, created_at: String)
}

fn item_from_row(row: ledger_sql.ItemRow) -> Item {
  Item(row.id, row.session, row.text, row.done == 1, row.created_at)
}

pub type Error {
  Invalid(String)
  NotFound
  Full
  Storage(String)
}

/// Adds an open item to `session`'s checklist.
pub fn add(
  store: storage.Storage,
  session: String,
  text: String,
) -> Result(Item, Error) {
  let text = string.trim(text)
  use _ <- result.try(case text, scalars.length(text) > max_text {
    "", _ -> Error(Invalid("an item needs text"))
    _, True ->
      Error(Invalid(
        "an item is at most " <> int.to_string(max_text) <> " characters",
      ))
    _, False -> Ok(Nil)
  })
  storage.query(store, fn(db) {
    use <- storage.transaction_with(db, Storage)
    use open <- result.try(
      ledger_sql.count_open_items(db: db, session: session)
      |> albedo_sqlite.first(missing: "count answered no row")
      |> result.map_error(Storage),
    )
    use <- bool.guard(open >= max_open, Error(Full))
    ledger_sql.insert_item(db: db, session: session, text: text)
    |> albedo_sqlite.first(missing: "insert answered no row")
    |> result.map(item_from_row)
    |> result.map_error(Storage)
  })
}

/// `session`'s items, open ones first, newest first within each, at most
/// `page` of them.
pub fn items(
  store: storage.Storage,
  session: String,
) -> Result(List(Item), Error) {
  storage.reading(store, ledger_sql.items(db: _, session: session, page: page))
  |> result.map(list.map(_, item_from_row))
  |> result.map_error(Storage)
}

/// `session`'s open items, oldest first: what the stop reminder lists.
/// `max_open` bounds them.
pub fn open(
  store: storage.Storage,
  session: String,
) -> Result(List(Item), Error) {
  storage.reading(store, open_in(_, session))
  |> result.map_error(Storage)
}

/// `session`'s open items, oldest first, when one of them has not been in a
/// reminder since `forget_reminders`, and marks them all reminded; or no
/// items when every open one has been.
pub fn remind(
  store: storage.Storage,
  session: String,
) -> Result(List(Item), Error) {
  storage.query(store, fn(db) {
    use <- storage.transaction_with(db, Storage)
    use unreminded <- result.try(
      ledger_sql.count_unreminded(db: db, session: session)
      |> albedo_sqlite.first(missing: "count answered no row")
      |> result.map_error(Storage),
    )
    use <- bool.guard(unreminded == 0, Ok([]))
    use _ <- result.try(
      ledger_sql.mark_reminded(db: db, session: session)
      |> result.map_error(Storage),
    )
    open_in(db, session) |> result.map_error(Storage)
  })
}

/// Lets `remind` list `session`'s open items again: the person wrote, so the
/// work they asked for may end with them still open.
pub fn forget_reminders(
  store: storage.Storage,
  session: String,
) -> Result(Nil, Error) {
  storage.query(store, ledger_sql.forget_reminders(db: _, session: session))
  |> result.map_error(Storage)
}

/// `open`, read on `db`: an import's activation reads inside its own
/// transaction.
pub fn open_in(
  db: sqlight.Connection,
  session: String,
) -> Result(List(Item), String) {
  ledger_sql.open_in(db: db, session: session)
  |> result.map(list.map(_, item_from_row))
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
      use found <- result.try(ledger_sql.mark_item_done(
        db: db,
        session: session,
        id: id,
      ))
      // Rows from older daemons have no completion order. They precede new
      // completions and keep their relative creation order.
      use _ <- result.try(ledger_sql.prune_completed_items(
        db: db,
        session: session,
        max_done: max_done,
      ))
      Ok(found)
    })
  })
  |> result.map_error(Storage)
  |> albedo_sqlite.first(missing: NotFound)
  |> result.map(item_from_row)
}

pub fn to_json(item: Item) -> json.Json {
  json.object([
    #("id", json.int(item.id)),
    #("text", json.string(item.text)),
    #("done", json.bool(item.done)),
    #("created_at", json.string(item.created_at)),
  ])
}
