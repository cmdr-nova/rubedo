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
////
//// Each of these reads, and `file_in`, keeps the session rule of the
//// history reads (`storage.permit_session`): a handle reads or files the
//// letters to the session it is bound to, and another session's only when
//// its extension declares `Correspondence`. A host handle reaches every
//// session's.
////
//// Core runs every statement on the inbox (`core_tables.Mail`); these
//// functions check the caller's capabilities and session rule first, and
//// `file_in` checks the recipients it found before it files, on the
//// caller's connection inside its transaction.

import albedo_bytes/ids
import albedo_sdk/core_tables
import albedo_sdk/storage
import gleam/dict.{type Dict}
import gleam/json
import gleam/list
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
    /// Whether `recipient` (the second argument) sent a non-dropped letter to
    /// `sender` (the third) that crossed `sender`'s latest delivered `request`
    /// in flight or went out after `sender` sent it.
    crossed: fn(storage.Storage, String, String) -> Result(Bool, String),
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
const module = "albedo_sdk/mail"

/// Where one letter in the daemon's inbox stands: who it is for, when it
/// was stored, when it was delivered or dropped, how many deliveries were
/// attempted, and the last attempt's error. Times are Unix milliseconds.
pub type Status =
  core_tables.Status

fn rows(db: storage.Storage) -> core_tables.Mail {
  storage.core(db).mail
}

/// Ok when `db` may reach the letters of each of `sessions` through
/// `function`, under the session rule `capability.session_functions` lists
/// it with.
fn permit_sessions(
  db: storage.Storage,
  function: String,
  sessions: List(String),
) -> Result(Nil, String) {
  list.unique(sessions)
  |> list.try_each(storage.permit_session(db, module, function, _))
}

/// `letters`, once `db` may read the recipient of each one through
/// `function`.
fn permitted(
  db: storage.Storage,
  function: String,
  letters: List(Status),
) -> Result(List(Status), String) {
  permit_sessions(
    db,
    function,
    list.map(letters, fn(letter) { letter.recipient }),
  )
  |> result.replace(letters)
}

/// The status of each letter `ids` names that the inbox holds, in no
/// particular order, read on the caller's connection inside its
/// transaction. An input posted with `input.Once(key)` is stored under the
/// ID `key`. It reads letters an extension posted through the inbox, so it
/// needs `Inbox`, and a letter to a session other than the one `db` is bound
/// to needs `Correspondence`.
pub fn statuses_in(
  db: storage.Storage,
  connection: sqlight.Connection,
  ids: List(String),
) -> Result(List(Status), String) {
  use _ <- result.try(storage.permit(db, module, "statuses_in"))
  case ids {
    [] -> Ok([])
    _ ->
      rows(db).statuses(connection, ids)
      |> result.try(permitted(db, "statuses_in", _))
  }
}

/// The letters still waiting for each of `recipients`, neither delivered
/// nor dropped, in no particular order, read on the caller's connection. A
/// recipient holds at most `pending_limit` of them. It needs `Inbox`, and a
/// recipient other than the session `db` is bound to needs `Correspondence`.
pub fn queued_in(
  db: storage.Storage,
  connection: sqlight.Connection,
  recipients: List(String),
) -> Result(List(Status), String) {
  use _ <- result.try(storage.permit(db, module, "queued_in"))
  use _ <- result.try(permit_sessions(db, "queued_in", recipients))
  case recipients {
    [] -> Ok([])
    _ -> rows(db).queued(connection, recipients)
  }
}

/// Up to `limit` of the letters filed under `under` (`input.Filed`) that
/// were never delivered, waiting or dropped, with IDs after `after`, in ID
/// order, read on the caller's connection. An index on the grouping keeps
/// each page to the rows it returns, however many letters the grouping or
/// its recipient took before. It needs `Inbox`, and a page that holds a
/// letter to a session other than the one `db` is bound to needs `Correspondence`.
pub fn undelivered_in(
  db: storage.Storage,
  connection: sqlight.Connection,
  under: String,
  after: String,
  limit: Int,
) -> Result(List(Status), String) {
  use _ <- result.try(storage.permit(db, module, "undelivered_in"))
  rows(db).filed(connection, under, False, after, limit)
  |> result.try(permitted(db, "undelivered_in", _))
}

/// `undelivered_in` for the letters filed under `under` that were
/// delivered. It needs what `undelivered_in` needs.
pub fn delivered_in(
  db: storage.Storage,
  connection: sqlight.Connection,
  under: String,
  after: String,
  limit: Int,
) -> Result(List(Status), String) {
  use _ <- result.try(storage.permit(db, module, "delivered_in"))
  rows(db).filed(connection, under, True, after, limit)
  |> result.try(permitted(db, "delivered_in", _))
}

/// Files the letters `ids` names under `under`, as `input.Filed` would have
/// posted them, on the caller's connection. A letter already filed keeps
/// its grouping. For a producer that posted letters before it filed them.
/// It needs `Inbox`, and filing a letter to a session other than the one
/// `db` is bound to needs `Correspondence`; a refused call files none.
pub fn file_in(
  db: storage.Storage,
  connection: sqlight.Connection,
  under: String,
  ids: List(String),
) -> Result(Nil, String) {
  use _ <- result.try(storage.permit(db, module, "file_in"))
  case ids {
    [] -> Ok(Nil)
    _ -> {
      let mail = rows(db)
      use recipients <- result.try(mail.unfiled_recipients(connection, ids))
      use _ <- result.try(permit_sessions(db, "file_in", recipients))
      mail.file(connection, under, ids)
    }
  }
}

/// The sessions `sender` sent a task or request that was delivered, each
/// once. It reads a session's letters and answers other sessions' IDs, so
/// it needs `Mail` and `Sessions`, and a `sender` other than the session
/// `db` is bound to needs `Correspondence`.
pub fn requested(
  db: storage.Storage,
  sender: String,
) -> Result(List(String), String) {
  use _ <- result.try(storage.permit(db, module, "requested"))
  use _ <- result.try(storage.permit_session(db, module, "requested", sender))
  storage.reading(db, rows(db).requested(_, sender))
}

/// Open request counts `#(owed, awaiting)` for each of `ids` that has any,
/// keyed by session ID. Needs `Mail` and `Sessions`, and `Correspondence`
/// for any session other than the one `db` is bound to.
pub fn open_counts(
  db: storage.Storage,
  ids: List(String),
) -> Result(Dict(String, #(Int, Int)), String) {
  use _ <- result.try(storage.permit(db, module, "open_counts"))
  use _ <- result.try(permit_sessions(db, "open_counts", ids))
  let ids = list.unique(ids)
  case ids {
    [] -> Ok(dict.new())
    _ ->
      storage.snapshot(db, rows(db).open_counts(_, ids))
      |> result.map(fn(counts) {
        list.map(counts, fn(entry) { #(entry.0, #(entry.1, entry.2)) })
        |> dict.from_list
      })
  }
}
