//// Read persisted Honcho queues through a single SQLite statement. The actor
//// and database are separate observations, never an atomic drain proof.

import albedo_clock
import albedo_ext_honcho/generated/sql/ledger_sql as sql
import albedo_ext_honcho/worker
import albedo_sdk/release_queue
import albedo_sdk/storage
import gleam/result

pub fn snapshot(
  db: storage.Storage,
  manager: worker.Manager,
) -> Result(release_queue.Snapshot, String) {
  use activity <- result.try(worker.activity(manager))
  use rows <- result.try(
    storage.reading(db, fn(conn) {
      sql.release_counts(conn, albedo_clock.system_ms())
    }),
  )
  case rows {
    [row] ->
      Ok(release_queue.Snapshot(
        activity,
        [
          #("outbox_parts", row.outbox_parts),
          #("attempted_outbox_parts", row.attempted_outbox_parts),
          #("discord_jobs", row.discord_jobs),
          #("attempted_discord_jobs", row.attempted_discord_jobs),
          #("clone_requests", row.clone_requests),
          #("backfill_bindings", row.backfill_bindings),
          #("blocked_bindings", row.blocked_bindings),
          #("retry_bindings", row.retry_bindings),
          #("retry_discord_jobs", row.retry_discord_jobs),
        ],
        False,
      ))
    _ -> Error("Honcho queue inventory did not return one row")
  }
}
