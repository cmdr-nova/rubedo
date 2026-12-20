//// What this extension reports to `GET /stats` and the yearly wrapped.

import albedo_ext_artifacts/generated/sql/stats_sql
import albedo_sdk/extension
import albedo_sdk/storage
import albedo_sqlite
import gleam/result

/// Artifacts and their versions made in the window.
pub fn facts(
  db: storage.Storage,
  window: extension.StatsWindow,
) -> Result(List(extension.StatsFact), String) {
  use row <- result.map(
    storage.reading(db, stats_sql.facts(
      db: _,
      since: window.since_ms,
      until: window.until_ms,
    ))
    |> albedo_sqlite.first(missing: "artifacts unreadable"),
  )
  [
    extension.StatsFact("artifacts.created", "artifacts made", row.created),
    extension.StatsFact("artifacts.versions", "artifact versions", row.versions),
  ]
}
