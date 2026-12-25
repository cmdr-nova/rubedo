//// Read-only background queue evidence supplied by an extension to the host.
//// This is inventory, not a release permission or a remote completion proof.

import gleam/option.{type Option}

pub type Activity {
  Activity(
    running: Int,
    queued: Int,
    dirty: Int,
    retry_timers: Int,
    recovering: Bool,
  )
}

pub type Snapshot {
  Snapshot(
    /// None means the standard worker activity is not observed, never zero.
    activity: Option(Activity),
    /// Other measured runtime counters, such as protocol listeners.
    runtime_counts: List(#(String, Int)),
    durable_counts: List(#(String, Int)),
    coverage_complete: Bool,
  )
}

/// Return only counts, no job identifiers, content, destinations or errors
/// containing secrets. A stopped owner or failed storage read is an error.
pub type Observer =
  fn() -> Result(Snapshot, String)
