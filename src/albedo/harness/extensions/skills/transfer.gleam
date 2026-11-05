//// Skill load counts of moved sessions.

import albedo/transfer.{Table}

const scope = "session IN (SELECT id FROM transfer_scope)"

/// A project skill's source path lies under the workspace that moves.
pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "skills",
      [Table("skill_loads", 1, scope, ["sessions"])],
      [],
    ),
    workspaces: [#("skill_loads", "source")],
  )
}
