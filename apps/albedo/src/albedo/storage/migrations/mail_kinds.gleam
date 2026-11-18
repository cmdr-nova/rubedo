//// A mail table created before requests, events, stored inputs, notes or a
//// separate delivery checks its kind against a list without them; SQLite
//// cannot change a CHECK in place, so the table is copied into the current
//// schema once. The caller adds the newer columns first, so the copy keeps
//// them. An event's kind used to say when it was read; the copy splits that
//// into its kind and its delivery.

import albedo_sdk/store
import gleam/dynamic/decode
import gleam/result
import gleam/string
import sqlight

const copied =
  "id,recipient,sender,sender_name,kind,body,created_at,delivered_at,delivery_owner,attempts,last_error,position,display,payload,dropped_at,deliver,key"

/// `copied` as read from the older table.
const read =
  "id,recipient,sender,sender_name,CASE kind WHEN 'event_tool' THEN 'event' WHEN 'event_turn' THEN 'event' WHEN 'event_next' THEN 'note' ELSE kind END,body,created_at,delivered_at,delivery_owner,attempts,last_error,position,display,payload,dropped_at,CASE kind WHEN 'webhook' THEN 'wait' WHEN 'event_turn' THEN 'wait' WHEN 'acp' THEN 'alone' WHEN 'event_next' THEN 'next_turn' WHEN 'shell' THEN 'attach' ELSE 'steer' END,key"

/// `schema` creates the current table, under the name `mail`. The old table
/// is dropped rather than renamed: a rename would carry `mail_remote`'s
/// foreign key with it. With foreign keys on, dropping it deletes the
/// `mail_remote` rows that cascade from it, so they are kept aside and put
/// back.
pub fn apply(db: sqlight.Connection, schema: String) -> Result(Nil, String) {
  use _ <- result.try(repair_remote_parent(db, schema))
  use definition <- result.try(store.rows(
    db,
    "SELECT sql FROM sqlite_master WHERE type='table' AND name='mail'",
    [],
    decode.field(0, decode.string, decode.success),
  ))
  let current = case definition {
    [sql] -> string.contains(sql, "'request'") && string.contains(sql, "'job'")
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
          string.replace(schema, "EXISTS mail (", "EXISTS mail_new ("),
        ))
        use _ <- result.try(store.exec(
          db,
          "INSERT INTO mail_new("
            <> copied
            <> ") SELECT "
            <> read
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

/// An older rename-and-copy migration left SQLite pointing this child at
/// the retired table. Repair it even when the mail kind list is current.
/// The enclosing inbox initialisation transaction rolls back if a retained
/// letter cannot be attached to its parent.
fn repair_remote_parent(
  db: sqlight.Connection,
  schema: String,
) -> Result(Nil, String) {
  use stale <- result.try(store.one(
    db,
    "SELECT EXISTS(SELECT 1 FROM pragma_foreign_key_list('mail_remote')
      WHERE [from]='letter' AND [to]='id' AND [table] IN ('mail_old_kinds','mail_before_events'))",
    [],
    decode.field(0, sqlight.decode_bool(), decode.success),
    "could not read remote mail schema",
  ))
  case stale {
    False -> Ok(Nil)
    True -> {
      use _ <- result.try(store.exec(
        db,
        "ALTER TABLE mail_remote RENAME TO mail_remote_legacy_parent",
      ))
      use _ <- result.try(store.exec(db, schema))
      store.exec(
        db,
        "INSERT INTO mail_remote(letter,sender,peer,host)
        SELECT letter,sender,peer,host FROM mail_remote_legacy_parent;
        DROP TABLE mail_remote_legacy_parent",
      )
    }
  }
}
