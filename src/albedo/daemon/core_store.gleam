//// The typed operations over core's tables that the daemon starts its store
//// with (`sdk/core_tables`). Each area's operations live with that area's
//// schema and migrations; this module only gathers them.

import albedo/daemon/family
import albedo/daemon/images
import albedo/daemon/mail
import albedo/daemon/requests
import albedo/daemon/session_rows
import albedo/daemon/transcript_rows
import albedo/daemon/transfers
import albedo/harness/sdk/core_tables

/// The operations every store the daemon starts carries.
pub fn tables() -> core_tables.Tables {
  core_tables.Tables(
    sessions: session_rows.operations(),
    family: family.operations(),
    transcript: transcript_rows.operations(),
    mail: mail.operations(),
    images: images.operations(),
    requests: requests.operations(),
    transfers: transfers.operations(),
  )
}
