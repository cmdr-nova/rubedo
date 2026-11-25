//// Skill load counts of moved sessions.

import albedo_sdk/transfer.{Table}

/// A project skill's source path lies under the workspace that moves.
pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "skills",
      [Table("skill_loads", 1, transfer.session_scope)],
      [],
    ),
    workspaces: [#("skill_loads", "source")],
  )
}
