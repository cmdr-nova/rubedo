//// Letters between agents: the requests and replies they owe each other. A
//// session sends a letter through `host.Context.send_mail`. Anything else a
//// session should read is posted through `sdk/input`.
////
//// The letters live in the daemon's inbox. The host hands its reads over
//// them to an extension as `Letters`, in `extension.Preparation` and
//// `host.Context`.
////
//// An extension that posts through the inbox reads where its letters stand
//// with `statuses_in` and `queued_in`, which need `Inbox`. `requested`
//// lists whom a session asked for work, which needs `Mail` and `Sessions`.

import albedo/harness/sdk/ids
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option}
import gleam/result
import sqlight

/// Rows one recipient's inbox holds waiting.
pub const pending_limit = 1000

/// The daemon's reads over agents' letters. Only the daemon builds one. Call
/// them as fields, for example `context.letters.open_json(db, session)`.
pub type Letters {
  Letters(
    /// Senders whose delivered requests the recipient (the second argument)
    /// has not answered. A parent's ordinary message also requires a child
    /// reply. Per-sender lookup failures are omitted; failure to list
    /// candidate senders returns an error.
    owed_requesters: fn(storage.Storage, String) -> Result(List(String), String),
    /// Whether the child's (the second argument) latest reply predates the
    /// parent's (the third) latest delivered task, request, or
    /// parent-to-child message. No delivered request returns false.
    owes_reply: fn(storage.Storage, String, String) -> Result(Bool, String),
    /// The session's sent and received open-request summary as JSON. Only
    /// delivered request letters contribute to the displayed request rows.
    open_json: fn(storage.Storage, String) -> Result(json.Json, String),
  )
}

/// Generate a mail ID from 16 cryptographically random bytes encoded as hex.
pub fn new_id() -> String {
  ids.random_hex(16)
}

/// This module's path, as `capability.functions` names it.
const module = "albedo/harness/sdk/mail"

/// Where one letter in the daemon's inbox stands: who it is for, when it
/// was stored, when it was delivered or dropped, how many deliveries were
/// attempted, and the last attempt's error. Times are Unix milliseconds.
pub type Status {
  Status(
    id: String,
    recipient: String,
    created_at: Int,
    delivered_at: Option(Int),
    dropped_at: Option(Int),
    attempts: Int,
    last_error: Option(String),
  )
}

const status_columns =
  "id,recipient,created_at,delivered_at,dropped_at,attempts,last_error"

fn status_decoder() -> decode.Decoder(Status) {
  use id <- decode.field(0, decode.string)
  use recipient <- decode.field(1, decode.string)
  use created_at <- decode.field(2, decode.int)
  use delivered_at <- decode.field(3, decode.optional(decode.int))
  use dropped_at <- decode.field(4, decode.optional(decode.int))
  use attempts <- decode.field(5, decode.int)
  use last_error <- decode.field(6, decode.optional(decode.string))
  decode.success(Status(
    id,
    recipient,
    created_at,
    delivered_at,
    dropped_at,
    attempts,
    last_error,
  ))
}

fn id_list(ids: List(String)) -> sqlight.Value {
  sqlight.text(json.to_string(json.array(ids, json.string)))
}

/// The status of each letter `ids` names that the inbox holds, in no
/// particular order, read on the caller's connection inside its
/// transaction. An input posted with `input.Once(key)` is stored under the
/// ID `key`. It reads letters an extension posted through the inbox, so it
/// needs `Inbox`.
pub fn statuses_in(
  db: storage.Storage,
  connection: sqlight.Connection,
  ids: List(String),
) -> Result(List(Status), String) {
  use _ <- result.try(storage.permit(db, module, "statuses_in"))
  case ids {
    [] -> Ok([])
    _ ->
      store.rows(
        connection,
        "SELECT "
          <> status_columns
          <> " FROM mail WHERE id IN (SELECT value FROM json_each(?))",
        [id_list(ids)],
        status_decoder(),
      )
  }
}

/// The letters still waiting for each of `recipients`, neither delivered
/// nor dropped, in no particular order, read on the caller's connection. A
/// recipient holds at most `pending_limit` of them. It needs `Inbox`.
pub fn queued_in(
  db: storage.Storage,
  connection: sqlight.Connection,
  recipients: List(String),
) -> Result(List(Status), String) {
  use _ <- result.try(storage.permit(db, module, "queued_in"))
  case recipients {
    [] -> Ok([])
    _ ->
      store.rows(
        connection,
        "SELECT "
          <> status_columns
          <> " FROM mail WHERE recipient IN (SELECT value FROM json_each(?)) AND delivered_at IS NULL AND dropped_at IS NULL",
        [id_list(recipients)],
        status_decoder(),
      )
  }
}

/// Up to `limit` of the letters filed under `under` (`input.Filed`) that
/// were never delivered, waiting or dropped, with IDs after `after`, in ID
/// order, read on the caller's connection. An index on the grouping keeps
/// each page to the rows it returns, however many letters the grouping or
/// its recipient took before. It needs `Inbox`.
pub fn undelivered_in(
  db: storage.Storage,
  connection: sqlight.Connection,
  under: String,
  after: String,
  limit: Int,
) -> Result(List(Status), String) {
  use _ <- result.try(storage.permit(db, module, "undelivered_in"))
  filed_page(connection, under, "delivered_at IS NULL", after, limit)
}

/// `undelivered_in` for the letters filed under `under` that were
/// delivered. It needs `Inbox`.
pub fn delivered_in(
  db: storage.Storage,
  connection: sqlight.Connection,
  under: String,
  after: String,
  limit: Int,
) -> Result(List(Status), String) {
  use _ <- result.try(storage.permit(db, module, "delivered_in"))
  filed_page(connection, under, "delivered_at IS NOT NULL", after, limit)
}

fn filed_page(
  connection: sqlight.Connection,
  under: String,
  state: String,
  after: String,
  limit: Int,
) -> Result(List(Status), String) {
  store.rows(
    connection,
    "SELECT "
      <> status_columns
      <> " FROM mail WHERE filed=? AND filed IS NOT NULL AND "
      <> state
      <> " AND id>? ORDER BY id LIMIT ?",
    [sqlight.text(under), sqlight.text(after), sqlight.int(limit)],
    status_decoder(),
  )
}

/// Files the letters `ids` names under `under`, as `input.Filed` would have
/// posted them, on the caller's connection. A letter already filed keeps
/// its grouping. For a producer that posted letters before it filed them.
/// It needs `Inbox`.
pub fn file_in(
  db: storage.Storage,
  connection: sqlight.Connection,
  under: String,
  ids: List(String),
) -> Result(Nil, String) {
  use _ <- result.try(storage.permit(db, module, "file_in"))
  case ids {
    [] -> Ok(Nil)
    _ ->
      store.run(
        connection,
        "UPDATE mail SET filed=? WHERE filed IS NULL AND id IN (SELECT value FROM json_each(?))",
        [sqlight.text(under), id_list(ids)],
      )
  }
}

/// The sessions `sender` sent a task or request that was delivered, each
/// once. It reads a session's letters and answers other sessions' IDs, so
/// it needs `Mail` and `Sessions`.
pub fn requested(
  db: storage.Storage,
  sender: String,
) -> Result(List(String), String) {
  use _ <- result.try(storage.permit(db, module, "requested"))
  storage.read(
    db,
    "SELECT DISTINCT recipient FROM mail WHERE sender=? AND kind IN ('task','request') AND delivered_at IS NOT NULL",
    [sqlight.text(sender)],
    decode.field(0, decode.string, decode.success),
  )
}
