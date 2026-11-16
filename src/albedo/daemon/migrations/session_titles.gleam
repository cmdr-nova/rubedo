//// Mark sessions with existing history as having used their initial title attempt.

import albedo/harness/sdk/store
import albedo_clock
import gleam/dynamic/decode
import gleam/result
import sqlight

pub fn run(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use applied <- result.try(store.rows(
        db,
        "SELECT 1 FROM migrations WHERE name='session_titles'",
        [],
        decode.dynamic,
      ))
      case applied {
        [_, ..] -> Ok(Nil)
        [] -> {
          use _ <- result.try(store.exec(
            db,
            "UPDATE sessions SET auto_title_attempted=1 WHERE auto_title_attempted=0 AND (EXISTS(SELECT 1 FROM transcript WHERE session=sessions.id) OR EXISTS(SELECT 1 FROM submission_events WHERE session=sessions.id) OR EXISTS(SELECT 1 FROM pending_inputs WHERE session=sessions.id));",
          ))
          store.run(
            db,
            "INSERT OR IGNORE INTO migrations(name, applied_at) VALUES('session_titles', ?)",
            [sqlight.int(albedo_clock.system_seconds())],
          )
        }
      }
    })
  })
}
