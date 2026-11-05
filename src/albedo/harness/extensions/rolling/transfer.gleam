//// Rolling summary state for moved sessions.

import albedo/transfer.{Table}

const scope = "session IN (SELECT id FROM transfer_scope)"

pub fn adapter() -> transfer.Adapter {
  transfer.declare(
    "rolling",
    [
      Table("rolling_compaction_state", 1, scope, ["sessions"]),
    ],
    [],
  )
}
