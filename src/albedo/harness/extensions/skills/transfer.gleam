//// Skill load counts of moved sessions.

import albedo/transfer.{Table}

const scope = "session IN (SELECT id FROM transfer_scope)"

pub fn adapter() -> transfer.Adapter {
  transfer.declare(
    "skills",
    [
      Table("skill_loads", 1, scope, ["sessions"]),
    ],
    [],
  )
}
