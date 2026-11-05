//// Vents filed by moved sessions.

import albedo/transfer.{Table}

const scope = "session IN (SELECT id FROM transfer_scope)"

pub fn adapter() -> transfer.Adapter {
  transfer.declare(
    "paperclips",
    [
      Table("paperclips", 1, scope, []),
    ],
    [],
  )
}
