//// Bounded observations of durable session history. The daemon owns storage;
//// callers keep the captured boundary through every related range read.

import albedo/daemon/conversation
import albedo/daemon/store
import albedo/harness/sdk/session_info
import albedo/harness/sdk/transcript
import gleam/option.{type Option}

pub type Info =
  session_info.Info

pub type Snapshot =
  transcript.Snapshot

pub type SourceStats =
  transcript.SourceStats

pub type FoldStep(a) =
  transcript.FoldStep(a)

pub type UploadedImage =
  transcript.UploadedImage

/// Session metadata without allocating or waking a runtime.
pub fn get(ledger: store.Store, session: String) -> Result(Info, String) {
  conversation.get(ledger, session)
}

/// Sessions in workspace activity order, with the family display name.
/// An empty workspace includes all sessions; importing sessions are excluded.
pub fn sessions(
  ledger: store.Store,
  workspace: String,
) -> Result(List(#(Info, String)), String) {
  conversation.list_with_family(ledger, workspace)
}

/// The editor identity recorded for the session, without resolving its lease.
pub fn acp_marker(
  ledger: store.Store,
  session: String,
) -> Result(Option(String), String) {
  conversation.acp_marker(ledger, session)
}

/// Capture this session's transcript and continuation append boundaries.
/// Reuse the returned snapshot for related reads instead of recapturing it.
pub fn snapshot(
  ledger: store.Store,
  session: String,
) -> Result(Snapshot, String) {
  conversation.snapshot(ledger, session)
}

/// Measure user and image-fit rows through the captured boundary.
/// `covered` is the last covered sequence. Return the latest user sequence,
/// whether any row remains uncovered, and the count of uncovered user rows.
pub fn source_stats(
  ledger: store.Store,
  snapshot: Snapshot,
  covered: Int,
) -> Result(SourceStats, String) {
  conversation.source_stats(ledger, snapshot, covered)
}

/// Find the `nth` user or image-fit row counting backward from the snapshot.
/// Pass 1 for the newest. Return `None` when there are fewer rows.
pub fn latest_user_seq(
  ledger: store.Store,
  snapshot: Snapshot,
  nth: Int,
) -> Result(Option(Int), String) {
  conversation.latest_user_seq(ledger, snapshot, nth)
}

/// Return the first and last transcript sequences strictly before `seq`,
/// or `None` when empty. This uses the snapshot's session ID but does not clamp
/// `seq` to its upper bound; the caller must choose a boundary within the snapshot.
pub fn rows_before(
  ledger: store.Store,
  snapshot: Snapshot,
  seq: Int,
) -> Result(Option(#(Int, Int)), String) {
  conversation.rows_before(ledger, snapshot, seq)
}

/// Fold chronologically inside the captured boundary. Stop avoids the next page;
/// image fits at that boundary still apply to the selected earlier rows.
pub fn fold_sources(
  ledger: store.Store,
  snapshot: Snapshot,
  first: Int,
  last: Int,
  acc: a,
  step: fn(a, transcript.SourcedEntry) -> FoldStep(a),
) -> Result(a, String) {
  conversation.fold_sources(ledger, snapshot, first, last, acc, step)
}

/// Read one bounded page of original user uploads; ImageBefore resumes the scan.
pub fn uploaded_image(
  ledger: store.Store,
  session: String,
  position: Option(Int),
  index: Int,
  before: Int,
) -> Result(UploadedImage, String) {
  conversation.uploaded_image(ledger, session, position, index, before)
}
