//// Visit receipts (`session_configuration.visit`, the `recordVisit` route).

import albedo/history/conversation
import albedo/refusal
import albedo/session/family
import albedo/session/session_configuration as config
import albedo/storage/core_store
import albedo/support/uuid
import albedo_model as types
import albedo_sdk/session_info
import albedo_sdk/store
import gleam/option.{None}

/// A visit to a session that does not exist answered `Unavailable`, which
/// the route sends as a retryable 503, so a client retried a visit that
/// could never count. It is not found, and records no receipt.
pub fn a_visit_to_a_missing_session_is_not_found_test() -> Nil {
  let path = "/tmp/albedo-visit-receipts-" <> uuid.v7() <> ".db"
  let ledger = open(path)
  let session = uuid.v7()
  let visit = uuid.v7()
  assert config.visit(ledger, session, visit) == Error(refusal.SessionNotFound)
  create(ledger, session)
  let assert Ok(#(config.Visit(_, _, 1), True)) =
    config.visit(ledger, session, visit)
  store.close(ledger)
  let _ = delete_file(path)
  Nil
}

fn open(path: String) -> store.Store {
  // The extensions table belongs to the extension runtime, which a
  // configuration read joins.
  let assert Ok(ledger) =
    store.start(
      path,
      "CREATE TABLE IF NOT EXISTS session_extensions(session TEXT NOT NULL,name TEXT NOT NULL,enabled INTEGER NOT NULL,PRIMARY KEY(session,name));",
      core_store.tables(),
    )
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(ledger)
  ledger
}

fn create(ledger: store.Store, id: String) -> Nil {
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        id,
        "visited",
        "/tmp",
        "provider",
        "model",
        types.Responses,
        session_info.Idle,
        None,
        None,
        False,
        None,
      ),
    )
  Nil
}

@external(erlang, "file", "delete")
fn delete_file(path: String) -> Result(Nil, Nil)
