//// Letters between agents: the requests and replies they owe each other. A
//// session sends a letter through `host.Context.send_mail`. Anything else a
//// session should read is posted through `sdk/input`.
////
//// The letters live in the daemon's inbox. The daemon serves the reads below
//// as `Letters` before any extension is installed.

import albedo/harness/sdk/ids
import albedo/harness/sdk/input
import albedo/harness/sdk/store
import gleam/json
import gleam/result

/// Rows one recipient's inbox holds waiting.
pub const pending_limit = 1000

/// The daemon's reads over agents' letters. Only the daemon builds one, and
/// it serves it once before extensions are installed.
pub type Letters {
  Letters(
    owed_requesters: fn(store.Store, String) -> Result(List(String), String),
    owes_reply: fn(store.Store, String, String) -> Result(Bool, String),
    open_json: fn(store.Store, String) -> Result(json.Json, String),
  )
}

/// Install the daemon's letter reads. Serving the same value again changes
/// nothing.
pub fn serve(letters: Letters) -> Nil {
  serve_port("letters", letters)
}

fn letters() -> Result(Letters, String) {
  served("letters") |> result.replace_error("mail is unavailable")
}

/// Create or upgrade the daemon-owned mail tables during installation.
/// Database errors propagate.
pub fn initialise(db: store.Store) -> Result(Nil, String) {
  input.initialise(db)
}

/// List senders whose delivered requests this recipient has not answered.
/// A parent's ordinary message also requires a child reply. Per-sender lookup
/// failures are omitted; failure to list candidate senders returns an error.
pub fn owed_requesters(
  db: store.Store,
  recipient: String,
) -> Result(List(String), String) {
  use letters <- result.try(letters())
  letters.owed_requesters(db, recipient)
}

/// Whether the child's latest reply predates the parent's latest delivered
/// task, request, or parent-to-child message. No delivered request returns false.
pub fn owes_reply(
  db: store.Store,
  child: String,
  parent: String,
) -> Result(Bool, String) {
  use letters <- result.try(letters())
  letters.owes_reply(db, child, parent)
}

/// Build the session's sent and received open-request summary as JSON.
/// Only delivered request letters contribute to the displayed request rows.
pub fn open_json(
  db: store.Store,
  session: String,
) -> Result(json.Json, String) {
  use letters <- result.try(letters())
  letters.open_json(db, session)
}

/// Generate a mail ID from 16 cryptographically random bytes encoded as hex.
pub fn new_id() -> String {
  ids.random_hex(16)
}

@external(erlang, "albedo_sdk_ports", "serve")
fn serve_port(name: String, letters: Letters) -> Nil

@external(erlang, "albedo_sdk_ports", "served")
fn served(name: String) -> Result(Letters, Nil)
