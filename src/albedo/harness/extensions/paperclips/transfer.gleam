//// Vents filed by moved sessions.

import albedo/harness/sdk/transfer.{RowId, Shift, Table}

const scope = "session IN (SELECT id FROM transfer_scope)"

pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare("paperclips", [Table("paperclips", 1, scope)], []),
    shifts: [Shift("paperclips", "id", RowId("paperclips"))],
    workspaces: [#("paperclips", "cwd")],
  )
}
