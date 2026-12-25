//// Counts of persisted Honcho queues and uncaptured transcript boundaries.
//// SQLite observations share one snapshot; the actor is separate.

import albedo_clock
import albedo_ext_honcho/generated/sql/ledger_sql as sql
import albedo_ext_honcho/worker
import albedo_sdk/history
import albedo_sdk/release_queue
import albedo_sdk/storage
import gleam/bool
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/result
import sqlight

pub fn snapshot(
  db: storage.Storage,
  manager: worker.Manager,
) -> Result(release_queue.Snapshot, String) {
  use activity <- result.try(worker.activity(manager))
  use counts <- result.map(durable_counts(db))
  release_queue.Snapshot(Some(activity), [], counts, False)
}

/// Observe persisted backlog even when no delivery attempt is running.
pub fn durable_counts(
  db: storage.Storage,
) -> Result(List(#(String, Int)), String) {
  storage.snapshot(db, fn(conn) { durable(db, conn) })
}

fn durable(
  db: storage.Storage,
  conn: sqlight.Connection,
) -> Result(List(#(String, Int)), String) {
  use rows <- result.try(sql.release_counts(conn, albedo_clock.system_ms()))
  use gaps <- result.try(capture_gaps(db, conn))
  case rows {
    [row] ->
      Ok(list.append(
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
        gaps,
      ))
    _ -> Error("Honcho queue inventory did not return one row")
  }
}

fn capture_gaps(
  db: storage.Storage,
  conn: sqlight.Connection,
) -> Result(List(#(String, Int)), String) {
  use cursors <- result.try(sql.release_cursors(conn))
  use bounds <- result.try(history.upper_bounds_in(
    db,
    conn,
    list.map(cursors, fn(row) { row.session }),
  ))
  let bounds = dict.from_list(bounds)
  use counts <- result.map(
    list.try_fold(cursors, #(0, 0, 0, 0), fn(counts, row) {
      use #(upper, rewrite_from) <- result.map(
        dict.get(bounds, row.session)
        |> result.replace_error("missing transcript boundary"),
      )
      let tail = flag(row.cursor < upper)
      let backfill =
        flag(
          row.backfill_cursor >= 0
          && row.backfill_cursor < int.min(row.start_seq, upper),
        )
      #(
        counts.0 + tail,
        counts.1 + backfill,
        counts.2 + flag(row.cursor > upper),
        counts.3 + flag(rewrite_from >= 0 && rewrite_from <= row.cursor),
      )
    }),
  )
  [
    #("uncaptured_tail_bindings", counts.0),
    #("uncaptured_backfill_bindings", counts.1),
    #("cursor_ahead_bindings", counts.2),
    #("rewrite_evidence_bindings", counts.3),
  ]
}

fn flag(value: Bool) -> Int {
  use <- bool.guard(value, 1)
  0
}
