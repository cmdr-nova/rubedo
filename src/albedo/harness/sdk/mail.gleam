//// Durable mail operations for extensions. Insert participates in the caller
//// transaction; notify the dispatcher only after that transaction commits.

import albedo/daemon/forwarding
import albedo/daemon/mail
import albedo/daemon/store
import albedo/harness/sdk/letter
import gleam/json
import sqlight

/// Rows one recipient's inbox holds waiting.
pub const pending_limit = mail.pending_limit

/// Create or upgrade the daemon-owned mail tables during installation.
/// Database errors propagate.
pub fn initialise(db: store.Store) -> Result(Nil, String) {
  mail.initialise(db)
}

/// Insert a letter using the caller's connection and transaction.
/// `Ok(False)` means the recipient's inbox is full. Database errors propagate.
/// The caller validates the letter and commits before calling `deliver` or
/// `waiting`; insertion alone does not admit the letter to a session.
pub fn insert(
  connection: sqlight.Connection,
  letter: letter.Letter,
) -> Result(Bool, String) {
  mail.insert(connection, letter)
}

/// List senders whose delivered requests this recipient has not answered.
/// A parent's ordinary message also requires a child reply. Per-sender lookup
/// failures are omitted; failure to list candidate senders returns an error.
pub fn owed_requesters(
  db: store.Store,
  recipient: String,
) -> Result(List(String), String) {
  mail.owed_requesters(db, recipient)
}

/// Whether the child's latest reply predates the parent's latest delivered
/// task, request, or parent-to-child message. No delivered request returns false.
pub fn owes_reply(
  db: store.Store,
  child: String,
  parent: String,
) -> Result(Bool, String) {
  mail.owes_reply(db, child, parent)
}

/// Build the session's sent and received open-request summary as JSON.
/// Only delivered request letters contribute to the displayed request rows.
pub fn open_json(
  db: store.Store,
  session: String,
) -> Result(json.Json, String) {
  mail.open_json(db, session)
}

/// Offer an already committed letter to its recipient's mailbox.
/// Return the mailbox's acceptance result; on error, wake the durable dispatcher
/// for retry. This does not insert a letter or bypass session admission.
pub fn deliver(letter: letter.Letter) -> Result(Bool, String) {
  mail.deliver(letter)
}

/// Notify the dispatcher that committed mail needs another delivery attempt.
/// Call after commit or when a busy recipient becomes available.
pub fn waiting() -> Nil {
  mail.waiting()
}

/// Generate a mail ID from 16 cryptographically random bytes encoded as hex.
pub fn new_id() -> String {
  mail.new_id()
}

/// Resolve `to` relative to `from`, validate the body, and durably send locally
/// or through remote forwarding. Return a receipt, or a resolution, validation,
/// or storage error. A receipt does not mean the recipient has answered.
pub fn send(
  db: store.Store,
  from: String,
  to: String,
  body: String,
  kind: letter.Kind,
) -> Result(letter.Receipt, String) {
  forwarding.send(db, from, to, body, kind)
}
