import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_checklist/ledger/sql/insert_item.sql
///   src/albedo_ext_checklist/ledger/sql/items.sql
///   src/albedo_ext_checklist/ledger/sql/mark_item_done.sql
///   src/albedo_ext_checklist/ledger/sql/open_in.sql
pub type ItemRow {
  ItemRow(id: Int, session: String, text: String, done: Int, created_at: String)
}

fn item_row_decoder() -> decode.Decoder(ItemRow) {
  use id <- decode.field(0, decode.int)
  use session <- decode.field(1, decode.string)
  use text <- decode.field(2, decode.string)
  use done <- decode.field(3, decode.int)
  use created_at <- decode.field(4, decode.string)
  decode.success(ItemRow(id:, session:, text:, done:, created_at:))
}

/// Generated from src/albedo_ext_checklist/ledger/sql/add_completion_order.sql
pub fn add_completion_order(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_ext_checklist/ledger/sql/add_completion_order.sql",
      #("checklist_items", [
        #(
          "completion_order",
          "ALTER TABLE checklist_items ADD COLUMN completion_order INTEGER;",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo_ext_checklist/ledger/sql/add_reminded.sql
pub fn add_reminded(db db: sqlight.Connection) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_ext_checklist/ledger/sql/add_reminded.sql",
      #("checklist_items", [
        #(
          "reminded",
          "ALTER TABLE checklist_items ADD COLUMN reminded INTEGER NOT NULL DEFAULT 0 CHECK(reminded IN (0, 1));",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo_ext_checklist/ledger/sql/count_open_items.sql
pub fn count_open_items(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(count(*) AS INTEGER) AS \"total!\" FROM checklist_items WHERE session=@session AND done=0",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_checklist/ledger/sql/count_unreminded.sql
pub fn count_unreminded(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(count(*) AS INTEGER) AS \"total!\" FROM checklist_items WHERE session=@session AND done=0 AND reminded=0",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_checklist/ledger/sql/delete_session.sql
pub fn delete_session(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM checklist_items WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_checklist/ledger/sql/forget_reminders.sql
pub fn forget_reminders(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE checklist_items SET reminded=0 WHERE session=@session AND done=0 AND reminded=1",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_checklist/ledger/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_checklist/ledger/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS checklist_items (\n  id INTEGER PRIMARY KEY AUTOINCREMENT,\n  session TEXT NOT NULL,\n  text TEXT NOT NULL CHECK(length(trim(text)) > 0),\n  done INTEGER NOT NULL DEFAULT 0 CHECK(done IN (0, 1)),\n  completion_order INTEGER,\n  reminded INTEGER NOT NULL DEFAULT 0 CHECK(reminded IN (0, 1)),\n  created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))\n);\nCREATE INDEX IF NOT EXISTS checklist_items_session\n  ON checklist_items(session, done, id);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_checklist/ledger/sql/insert_item.sql
pub fn insert_item(
  db db: sqlight.Connection,
  session session: String,
  text text: String,
) -> Result(List(ItemRow), String) {
  albedo_sqlite.rows(
    "INSERT INTO checklist_items(session, text) VALUES(@session, @text) RETURNING id, session, text, done, created_at",
    on: db,
    with: [sqlight.text(session), sqlight.text(text)],
    expecting: item_row_decoder(),
  )
}

/// Generated from src/albedo_ext_checklist/ledger/sql/items.sql
pub fn items(
  db db: sqlight.Connection,
  session session: String,
  page page: Int,
) -> Result(List(ItemRow), String) {
  albedo_sqlite.rows(
    "SELECT id, session, text, done, created_at FROM checklist_items WHERE session=@session ORDER BY done, id DESC LIMIT @page",
    on: db,
    with: [sqlight.text(session), sqlight.int(page)],
    expecting: item_row_decoder(),
  )
}

/// Generated from src/albedo_ext_checklist/ledger/sql/mark_item_done.sql
pub fn mark_item_done(
  db db: sqlight.Connection,
  session session: String,
  id id: Int,
) -> Result(List(ItemRow), String) {
  albedo_sqlite.rows(
    "UPDATE checklist_items SET done=1, completion_order=CASE WHEN done=0 THEN (SELECT coalesce(max(completion_order), 0)+1 FROM checklist_items WHERE session=@session AND done=1) ELSE completion_order END WHERE session=@session AND id=@id RETURNING id, session, text, done, created_at",
    on: db,
    with: [sqlight.text(session), sqlight.int(id)],
    expecting: item_row_decoder(),
  )
}

/// Generated from src/albedo_ext_checklist/ledger/sql/mark_reminded.sql
pub fn mark_reminded(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE checklist_items SET reminded=1 WHERE session=@session AND done=0 AND reminded=0",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_checklist/ledger/sql/open_in.sql
pub fn open_in(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(ItemRow), String) {
  albedo_sqlite.rows(
    "SELECT id, session, text, done, created_at FROM checklist_items WHERE session=@session AND done=0 ORDER BY id",
    on: db,
    with: [sqlight.text(session)],
    expecting: item_row_decoder(),
  )
}

/// Generated from src/albedo_ext_checklist/ledger/sql/prune_completed_items.sql
pub fn prune_completed_items(
  db db: sqlight.Connection,
  session session: String,
  max_done max_done: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM checklist_items WHERE id IN (SELECT id FROM checklist_items WHERE session=@session AND done=1 ORDER BY completion_order DESC, id DESC LIMIT -1 OFFSET @max_done)",
    on: db,
    with: [sqlight.text(session), sqlight.int(max_done)],
  )
}
