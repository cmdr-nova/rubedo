//// Ordered core data upgrades after schema initialisation, before sessions start.

import albedo/daemon/migrations/image_store
import albedo/daemon/migrations/pending_inputs_inbox
import albedo/daemon/migrations/session_profiles
import albedo/daemon/migrations/session_prompts
import albedo/daemon/migrations/session_titles
import albedo/daemon/migrations/transcript_classes
import albedo/daemon/migrations/usage_hours
import albedo/harness/sdk/store
import gleam/result

/// Upgrade image storage, classify transcript rows, note which profiles wrote
/// each session's rows, move session prompts to their own table, then move
/// waiting inputs into the inbox.
/// Extension upgrades follow via the runtime; this module knows only core
/// storage.
pub fn run(ledger: store.Store, backup: String) -> Result(Int, String) {
  use moved <- result.try(image_store.run(ledger, backup))
  use _ <- result.try(transcript_classes.run(ledger))
  use _ <- result.try(session_profiles.run(ledger))
  use _ <- result.try(session_prompts.run(ledger))
  use _ <- result.try(session_titles.run(ledger))
  use _ <- result.try(usage_hours.run(ledger))
  use _ <- result.try(pending_inputs_inbox.run(ledger))
  Ok(moved)
}
