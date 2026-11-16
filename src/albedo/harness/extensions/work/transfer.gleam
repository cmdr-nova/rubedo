//// Work items filed under the moved workspace.

import albedo/harness/sdk/transfer.{RowId, Shift, Table}

/// Ids are renumbered on the target; a parent keeps pointing at its item.
pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "work",
      [Table("work", 1, "cwd IN (SELECT path FROM transfer_workspace)")],
      [],
    ),
    shifts: [
      Shift("work", "id", RowId("work")),
      Shift("work", "parent", RowId("work")),
    ],
    workspaces: [#("work", "cwd")],
  )
}
