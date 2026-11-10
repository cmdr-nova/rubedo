//// Retire message excerpts without changing names chosen by people or models.

import albedo/daemon/store
import gleam/result

pub fn run(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    use _ <- result.try(store.exec(
      db,
      "UPDATE sessions SET auto_title_attempted=1 WHERE auto_title_attempted=0 AND (EXISTS(SELECT 1 FROM transcript WHERE session=sessions.id) OR EXISTS(SELECT 1 FROM submission_events WHERE session=sessions.id) OR EXISTS(SELECT 1 FROM pending_inputs WHERE session=sessions.id));",
    ))
    store.exec(
      db,
      "UPDATE sessions SET title='' WHERE title_by_model=0 AND title<>'' AND started_by IS NULL AND NOT EXISTS(SELECT 1 FROM session_family WHERE session=sessions.id)",
    )
  })
}
