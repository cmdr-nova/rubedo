//// Extension transfer operations. The daemon owns remote identity and relay
//// lifetimes; these operations retain its refusal and forwarding behavior.

import albedo/daemon/moves
import albedo/daemon/store
import gleam/dynamic
import gleam/option.{type Option}

/// POST a JSON body to `path` on the daemon this session moved to.
/// Return `None` while the session lives here, or the decoded remote response.
/// The relay closes after the call. Lookup and relay failures return errors.
pub fn ask_moved(
  ledger: store.Store,
  session: String,
  path: String,
  body: String,
) -> Result(Option(dynamic.Dynamic), String) {
  moves.ask_moved(ledger, session, path, body)
}

/// Record a transcript note that `what` arrived here after a session moved.
/// Do nothing for a session with no move record. Note-write failures are logged.
pub fn tell_refused(ledger: store.Store, session: String, what: String) -> Nil {
  moves.tell_refused(ledger, session, what)
}

/// Describe where a moved session's webhook sender should send deliveries.
/// Include `url` when known; otherwise tell the sender to obtain a new address.
pub fn hook_gone(
  ledger: store.Store,
  session: String,
  url: Option(String),
) -> String {
  moves.hook_gone(ledger, session, url)
}
