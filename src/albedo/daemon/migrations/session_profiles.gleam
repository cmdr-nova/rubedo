//// Which profiles wrote each session's rows, so a profile rename finds every
//// session with rows from it without reading the transcript.

import albedo/harness/sdk/store
import gleam/dynamic/decode
import gleam/result

/// Backfills `session_profiles` once, then triggers keep it as rows are
/// written. The backfill reads every row, payloads and all, so it runs in the
/// same transaction that installs the triggers: an interrupted start does it
/// again.
pub fn run(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use installed <- result.try(store.one(
        db,
        "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name='transcript_profile_insert'",
        [],
        decode.field(0, decode.int, decode.success),
        "schema unreadable",
      ))
      case installed {
        0 ->
          store.exec(
            db,
            "INSERT OR IGNORE INTO session_profiles(session,provider) SELECT session,provider FROM transcript WHERE provider IS NOT NULL GROUP BY session,provider;"
              <> "CREATE TRIGGER IF NOT EXISTS transcript_profile_insert AFTER INSERT ON transcript WHEN NEW.provider IS NOT NULL BEGIN INSERT OR IGNORE INTO session_profiles(session,provider) VALUES(NEW.session,NEW.provider); END;"
              <> "CREATE TRIGGER IF NOT EXISTS transcript_profile_update AFTER UPDATE OF provider ON transcript WHEN NEW.provider IS NOT NULL BEGIN INSERT OR IGNORE INTO session_profiles(session,provider) VALUES(NEW.session,NEW.provider); END;",
          )
        _ -> Ok(Nil)
      }
    })
  })
}
