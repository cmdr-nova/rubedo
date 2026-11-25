//// Vents filed by moved sessions.

import albedo_sdk/transfer.{RowId, Shift, Table}

pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "paperclips",
      [Table("paperclips", 1, transfer.session_scope)],
      [],
    ),
    shifts: [Shift("paperclips", "id", RowId("paperclips"))],
    workspaces: [#("paperclips", "cwd")],
  )
}
