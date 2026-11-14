//// Moves each session's known and pinned prompt out of `sessions` into
//// `session_prompts`, so the small updates every turn makes to a session row
//// no longer rewrite the prompt blobs stored beside them.

import albedo/harness/sdk/store
import gleam/bool
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import sqlight

const legacy = [
  "known_instructions", "known_context", "known_tools", "pinned_instructions",
  "pinned_context", "pinned_head",
]

/// Copies the legacy columns 16 sessions per transaction, clearing each copied
/// row in the same commit, then drops the columns. An interrupted run starts
/// over and finds only the rows it had not cleared. A value found in a legacy
/// column replaces the table's: only a daemon from before this upgrade writes
/// there.
pub fn run(ledger: store.Store) -> Result(Nil, String) {
  use present <- result.try(
    store.query(ledger, fn(db) {
      store.rows(
        db,
        "SELECT name FROM pragma_table_info('sessions')",
        [],
        decode.field(0, decode.string, decode.success),
      )
    }),
  )
  let present = list.filter(legacy, list.contains(present, _))
  use <- bool.guard(present == [], Ok(Nil))
  use _ <- result.try(pages(ledger, statements(present), ""))
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      list.try_each(present, fn(column) {
        store.exec(db, "ALTER TABLE sessions DROP COLUMN " <> column)
      })
    })
  })
}

/// The copies for the column groups present, then the statement clearing them;
/// each binds the page's exclusive lower and inclusive upper id.
fn statements(present: List(String)) -> List(String) {
  let has = list.contains(present, _)
  let range = " WHERE id>?1 AND id<=?2 AND "
  let known = case
    has("known_instructions") && has("known_context") && has("known_tools")
  {
    True ->
      Some(
        "INSERT INTO session_prompts(session,kind,instructions,context,tools) SELECT id,'known',known_instructions,known_context,known_tools FROM sessions"
        <> range
        <> "known_instructions IS NOT NULL AND known_context IS NOT NULL AND known_tools IS NOT NULL ON CONFLICT(session,kind) DO UPDATE SET instructions=excluded.instructions,context=excluded.context,tools=excluded.tools",
      )
    False -> None
  }
  let head = case has("pinned_head") {
    True -> "COALESCE(pinned_head,0)"
    False -> "0"
  }
  let pinned = case has("pinned_instructions") && has("pinned_context") {
    True ->
      Some(
        "INSERT INTO session_prompts(session,kind,instructions,context,head) SELECT id,'pinned',pinned_instructions,pinned_context,"
        <> head
        <> " FROM sessions"
        <> range
        <> "pinned_instructions IS NOT NULL AND pinned_context IS NOT NULL ON CONFLICT(session,kind) DO UPDATE SET instructions=excluded.instructions,context=excluded.context,head=excluded.head",
      )
    False -> None
  }
  let set = list.map(present, fn(column) { column <> "=NULL" })
  let held = list.map(present, fn(column) { column <> " IS NOT NULL" })
  let clear =
    "UPDATE sessions SET "
    <> string.join(set, ",")
    <> range
    <> "("
    <> string.join(held, " OR ")
    <> ")"
  option.values([known, pinned, Some(clear)])
}

fn pages(
  ledger: store.Store,
  statements: List(String),
  after: String,
) -> Result(Nil, String) {
  use page <- result.try(
    store.query(ledger, fn(db) {
      store.transaction(db, fn() {
        use last <- result.try(store.one(
          db,
          "SELECT MAX(id) FROM (SELECT id FROM sessions WHERE id>? ORDER BY id LIMIT 16)",
          [sqlight.text(after)],
          decode.field(0, decode.optional(decode.string), decode.success),
          "sessions unreadable",
        ))
        case last {
          None -> Ok(None)
          Some(last) -> {
            let bounds = [sqlight.text(after), sqlight.text(last)]
            list.try_each(statements, fn(sql) { store.run(db, sql, bounds) })
            |> result.replace(Some(last))
          }
        }
      })
    }),
  )
  case page {
    None -> Ok(Nil)
    Some(last) -> pages(ledger, statements, last)
  }
}
