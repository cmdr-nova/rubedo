//// The registry owns dispatch; this reports durable due and future jobs.

import albedo_clock
import albedo_ext_schedule/generated/sql/ledger_sql
import albedo_sdk/release_queue
import albedo_sdk/storage
import gleam/option.{None}
import gleam/result

pub fn snapshot(db: storage.Storage) -> Result(release_queue.Snapshot, String) {
  use rows <- result.try(
    storage.reading(db, fn(conn) {
      ledger_sql.release_counts(conn, albedo_clock.system_seconds())
    }),
  )
  case rows {
    [row] ->
      Ok(release_queue.Snapshot(
        None,
        [],
        [#("due_jobs", row.due_jobs), #("future_jobs", row.future_jobs)],
        False,
      ))
    _ -> Error("schedule queue inventory did not return one row")
  }
}
