//// Addresses of the daemon-owned webhook intake listener.

import albedo/daemon/webhook_intake
import gleam/int

/// Read the bound webhook intake port, or `Error(Nil)` if none is registered.
pub fn port() -> Result(Int, Nil) {
  webhook_intake.port()
}

/// The url a sender posts `hook`'s deliveries to on `port`.
pub fn delivery_url(port: Int, hook: String) -> String {
  "http://127.0.0.1:" <> int.to_string(port) <> delivery_path(hook)
}

/// `delivery_url` on the bound port, or the bare path where none is bound.
pub fn address(hook: String) -> String {
  case port() {
    Ok(port) -> delivery_url(port, hook)
    Error(Nil) -> delivery_path(hook)
  }
}

/// Build the intake path for an existing hook ID. This neither validates
/// nor URL-encodes the ID and does not register a hook.
pub fn delivery_path(hook: String) -> String {
  "/extensions/webhooks/hooks/" <> hook <> "/deliveries"
}
