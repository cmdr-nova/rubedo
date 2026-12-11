//// Python hooks of moved sessions.

import albedo_sdk/transfer.{Table}

pub fn adapter() -> transfer.Adapter {
  transfer.declare(
    "hooks",
    [
      Table("session_hooks", 1, transfer.session_scope),
    ],
    [],
  )
}
