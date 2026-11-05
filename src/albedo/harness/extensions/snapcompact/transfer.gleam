//// Snapcompact archives move; rendered frames are a rebuildable cache.

import albedo/transfer.{Excluded, Table}

const scope = "session IN (SELECT id FROM transfer_scope)"

pub fn adapter() -> transfer.Adapter {
  transfer.declare(
    "snapcompact-memory",
    [
      Table("snapcompact_archive", 1, scope, ["sessions"]),
    ],
    [
      Excluded(
        "snapcompact_frames",
        "render cache keyed by geometry and content",
      ),
    ],
  )
}
