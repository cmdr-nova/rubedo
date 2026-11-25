//// Compaction notes for moved sessions.

import albedo_sdk/transfer.{Table}

pub fn adapter() -> transfer.Adapter {
  transfer.declare(
    "notes",
    [
      Table("compaction_notes", 1, transfer.session_scope),
    ],
    [],
  )
}
