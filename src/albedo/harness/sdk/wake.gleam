//// A completed tool's notice, stored in the session's inbox through the
//// session's registered admission operation. It waits for a running turn to
//// end; the producer withdraws it if the result is read first.

import albedo/daemon/mail
import albedo/daemon/store
import albedo/harness/sdk/command
import gleam/result

pub type Outcome {
  /// Stored under this inbox id.
  Queued(id: String)
  Unavailable(reason: String)
}

/// Store a completed tool notice in the session's inbox and hand it over.
/// `origin` names its source, `display` is transcript text, and `text` is
/// model-visible content.
@external(erlang, "albedo_wakes", "deliver")
pub fn deliver(
  session: String,
  origin: String,
  display: String,
  text: String,
) -> Outcome

/// Take notices the session has not read yet out of its queue; ones it read
/// already are left alone.
pub fn withdraw(session: String, ids: List(String)) -> Result(Nil, String) {
  command.context(session).state(command.QueueDrop(ids))
  |> result.replace(Nil)
}

/// Which of these notices still wait for the session.
pub fn waiting(
  db: store.Store,
  session: String,
  ids: List(String),
) -> Result(List(String), String) {
  mail.still_waiting(db, session, ids)
}
