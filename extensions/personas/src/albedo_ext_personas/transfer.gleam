//// A move carries the session's selected snapshot, not the source catalog.

import albedo_sdk/transfer.{Excluded}

pub fn adapter() -> transfer.Adapter {
  transfer.declare("personas", [], [
    Excluded(
      "persona_heads",
      "local catalog selection; transferred sessions carry self-contained persona snapshots",
    ),
    Excluded(
      "persona_file_baselines",
      "local file-import provenance; not part of a moved session snapshot",
    ),
    Excluded(
      "persona_definitions",
      "local catalog revisions; transferred sessions preserve their pinned snapshots without importing colliding catalog identities",
    ),
  ])
}
