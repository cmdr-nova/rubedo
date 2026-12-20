//// What this extension reports to `GET /stats` and the yearly wrapped.

import albedo_ext_checklist/generated/sql/stats_sql
import albedo_sdk/extension
import albedo_sdk/storage
import albedo_sqlite
import gleam/result

/// Checked items added in the window. A session keeps only its latest checked
/// items, so older ones no longer count.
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
    |> albedo_sqlite.first(missing: "checklist unreadable"),
  )
  [
    extension.StatsFact(
      "checklist.checked",
      "checklist items checked",
      row.checked,
    ),
  ]
}
