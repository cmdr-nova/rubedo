//// Hourly counts of what was done here, so `GET /stats` reads a few rows
//// instead of the transcript: typed messages, stops, thinking time, turns
//// and how they ended, Python cells, tool calls by name, and sessions by
//// workspace. Like `usage_hours`, deleting a session leaves its counts.

import albedo/generated/sql/storage/migrations/stats_hours_sql
import albedo_sdk/store
import albedo_sqlite
import gleam/result

/// Backfills `stats_hours` from the rows that exist, once, then triggers keep
/// it as rows are written. The backfill and the triggers go in one
/// transaction: the triggers' presence is the marker, and an interrupted start
/// does it again.
///
/// A row counts where its session was worked in here: not while a transfer
/// imports the session, and not a row a fork or rewind copied from before the
/// session was created. Typed messages and stops count only in sessions
/// without a parent.
pub fn run(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use installed <- result.try(
        stats_hours_sql.has_trigger(db:)
        |> albedo_sqlite.first(missing: "schema unreadable"),
      )
      case installed {
        0 -> {
          use _ <- result.try(stats_hours_sql.backfill_transcript(db:))
          use _ <- result.try(stats_hours_sql.backfill_calls(db:))
          use _ <- result.try(stats_hours_sql.backfill_turns(db:))
          use _ <- result.try(stats_hours_sql.backfill_cells(db:))
          use _ <- result.try(stats_hours_sql.backfill_sessions(db:))
          stats_hours_sql.maintain_stats_hours(db:)
        }
        _ -> Ok(Nil)
      }
    })
  })
}
