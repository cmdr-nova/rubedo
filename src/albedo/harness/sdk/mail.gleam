//// Letters between agents: the requests and replies they owe each other. A
//// session sends a letter through `host.Context.send_mail`. Anything else a
//// session should read is posted through `sdk/input`.
////
//// The letters live in the daemon's inbox. The host hands its reads over
//// them to an extension as `Letters`, in `extension.Preparation` and
//// `host.Context`.

import albedo/harness/sdk/ids
import albedo/harness/sdk/storage
import gleam/json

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
