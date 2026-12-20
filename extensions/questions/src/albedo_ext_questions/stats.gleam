//// What this extension reports to `GET /stats` and the yearly wrapped.

import albedo_questions/ledger
import albedo_sdk/extension
import albedo_sdk/storage
import gleam/result

/// Question sets asked in the window.
pub fn facts(
  db: storage.Storage,
  window: extension.StatsWindow,
) -> Result(List(extension.StatsFact), String) {
  use asked <- result.map(ledger.asked(db, window.since_ms, window.until_ms))
  [extension.StatsFact("questions.asked", "question sets asked", asked)]
}
