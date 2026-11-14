//// A mail table created before requests, events or stored inputs checks its
//// kind against a list without them; SQLite cannot change a CHECK in place,
//// so the table is copied into the current schema once. The caller adds the
//// newer columns first, so the copy keeps them.

import albedo/daemon/store
import gleam/dynamic/decode
import gleam/result
import gleam/string
import sqlight

const copied =
  "id,recipient,sender,sender_name,kind,body,created_at,delivered_at,delivery_owner,attempts,last_error,position,display,payload,dropped_at"

/// `schema` creates the current table, under the name `mail`. The old table
/// is dropped rather than renamed: a rename would carry `mail_remote`'s
/// foreign key with it. With foreign keys on, dropping it deletes the
/// `mail_remote` rows that cascade from it, so they are kept aside and put
/// back.
pub fn apply(db: sqlight.Connection, schema: String) -> Result(Nil, String) {
  use definition <- result.try(store.rows(
    db,
    "SELECT sql FROM sqlite_master WHERE type='table' AND name='mail'",
    [],
    decode.field(0, decode.string, decode.success),
  ))
  let current = case definition {
    [sql] ->
      string.contains(sql, "'request'") && string.contains(sql, "'event_next'")
    _ -> True
  }
  case current {
    True -> Ok(Nil)
    False ->
      store.transaction(db, fn() {
        use _ <- result.try(store.exec(
          db,
          "CREATE TEMP TABLE mail_remote_kept AS SELECT * FROM mail_remote",
        ))
        use _ <- result.try(store.exec(
          db,
          string.replace(
            schema,
            "CREATE TABLE IF NOT EXISTS mail (",
            "CREATE TABLE mail_new (",
          ),
        ))
        use _ <- result.try(store.exec(
          db,
          "INSERT INTO mail_new("
            <> copied
            <> ") SELECT "
            <> copied
            <> " FROM mail",
        ))
        use _ <- result.try(store.exec(db, "DROP TABLE mail"))
        use _ <- result.try(store.exec(
          db,
          "ALTER TABLE mail_new RENAME TO mail",
        ))
        store.exec(
          db,
          "INSERT OR IGNORE INTO mail_remote SELECT * FROM mail_remote_kept; DROP TABLE temp.mail_remote_kept",
        )
      })
  }
}
