//// Read-only inventory of Photon delivery reservations and helper state.

import albedo_clock
import albedo_ext_photon/generated/sql/ledger_sql as sql
import albedo_ext_photon/manager
import albedo_sdk/release_queue
import albedo_sdk/storage
import gleam/bool
import gleam/option.{None}
import gleam/result

pub fn snapshot(
  db: storage.Storage,
  gateway: manager.Manager,
) -> Result(release_queue.Snapshot, String) {
  use state <- result.try(
    manager.snapshot(gateway) |> option.to_result("Photon manager unavailable"),
  )
  use rows <- result.try(storage.reading(db, sql.release_counts))
  case rows {
    [row] ->
      Ok(release_queue.Snapshot(
        None,
        [
          #("helper_present", flag(state.has_helper)),
          #("automatic_sender_present", flag(state.has_sender)),
          #(
            "helper_retry_pending",
            flag(
              state.failures > 0 && state.retry_at > albedo_clock.monotonic_ms(),
            ),
          ),
        ],
        [
          #("outbox_rows", row.outbox_rows),
          #("pending_reads", row.pending_reads),
          #("unconfirmed_replies", row.unconfirmed_replies),
          #("unconfirmed_sends", row.unconfirmed_sends),
        ],
        False,
      ))
    _ -> Error("Photon queue inventory did not return one row")
  }
}

fn flag(value: Bool) -> Int {
  use <- bool.guard(value, 1)
  0
}
