//// What this extension reports to `GET /stats` and the yearly wrapped.

import albedo_ext_paperclips/generated/sql/stats_sql
import albedo_sdk/extension
import albedo_sdk/storage
import albedo_sqlite
import gleam/result

/// Vents filed in the window, and vents resolved in it.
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
    |> albedo_sqlite.first(missing: "paperclips unreadable"),
  )
  [
    extension.StatsFact("paperclips.filed", "paperclips filed", row.filed),
    extension.StatsFact(
      "paperclips.resolved",
      "paperclips resolved",
      row.resolved,
    ),
  ]
}
