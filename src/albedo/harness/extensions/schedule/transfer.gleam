//// Scheduled prompts of moved sessions.

import albedo/transfer.{RowId, Shift, Table}

const scope = "session IN (SELECT id FROM transfer_scope)"

pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "schedule",
      [Table("schedules", 1, scope, ["sessions"])],
      [],
    ),
    shifts: [Shift("schedules", "id", RowId("schedules"))],
  )
}
