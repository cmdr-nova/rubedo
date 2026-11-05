//// Work items filed under the moved workspace.

import albedo/transfer.{Table}

pub fn adapter() -> transfer.Adapter {
  transfer.declare(
    "work",
    [Table("work", 1, "cwd IN (SELECT path FROM transfer_workspace)", [])],
    [],
  )
}
