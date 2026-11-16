//// Links stay with the daemon that made them; a transfer carries none.

import albedo/harness/sdk/transfer

pub fn adapter() -> transfer.Adapter {
  transfer.declare("links", [], [
    transfer.Excluded(
      "workspace_links",
      "link groups name this daemon's workspaces; a move does not relink them",
    ),
    transfer.Excluded(
      "link_revision_clock",
      "this daemon's link revision counter",
    ),
    transfer.Excluded(
      "link_revisions",
      "revisions of this daemon's link groups",
    ),
  ])
}
