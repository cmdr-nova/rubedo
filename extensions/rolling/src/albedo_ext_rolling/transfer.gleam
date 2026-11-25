//// Rolling summary state for moved sessions.

import albedo_sdk/transfer.{Table}

pub fn adapter() -> transfer.Adapter {
  transfer.declare(
    "rolling",
    [
      Table("rolling_compaction_state", 1, transfer.session_scope),
    ],
    [],
  )
}
