//// Notifications for extension-owned background services without a request
//// context. Request handlers use their supplied Daemon.invalidate callback.

import albedo/daemon/bus

/// Publish after the state change commits, never from a storage transaction.
pub fn invalidate(
  resources: List(String),
  sessions: List(String),
  all_sessions: Bool,
) -> Nil {
  bus.invalidate(resources, sessions, all_sessions)
}
