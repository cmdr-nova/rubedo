//// Compaction notes for moved sessions.

import albedo/harness/sdk/transfer.{Table}

const scope = "session IN (SELECT id FROM transfer_scope)"

pub fn adapter() -> transfer.Adapter {
  transfer.declare(
    "notes",
    [
      Table("compaction_notes", 1, scope),
    ],
    [],
  )
}
