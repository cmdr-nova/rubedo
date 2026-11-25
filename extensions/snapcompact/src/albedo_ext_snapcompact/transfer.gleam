//// Snapcompact archives move; rendered frames are a rebuildable cache.

import albedo_sdk/transfer.{Excluded, Table}

pub fn adapter() -> transfer.Adapter {
  transfer.declare(
    "snapcompact-memory",
    [
      Table("snapcompact_archive", 1, transfer.session_scope),
    ],
    [
      Excluded(
        "snapcompact_frames",
        "render cache keyed by geometry and content",
      ),
    ],
  )
}
