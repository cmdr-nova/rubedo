//// Hourly totals of what the provider calls used, so a usage summary reads a
//// few rows instead of the whole request ledger, and deleting a session does
//// not take its past use out of the totals.

import albedo/harness/sdk/store
import gleam/dynamic/decode
import gleam/result
import sqlight

// Imported history is inserted while its session is still importing. It made
// no provider call here, so only calls made after it is active count.
const trigger =
  "CREATE TRIGGER IF NOT EXISTS provider_requests_usage AFTER INSERT ON provider_requests WHEN (SELECT stage FROM sessions WHERE id=NEW.session)<>'importing' BEGIN INSERT INTO usage_hours(hour_ms,profile,provider,account,model,kind,calls,errors,input_tokens,cached_input_tokens,cache_creation_tokens,output_tokens,reasoning_tokens) VALUES(NEW.finished_ms/3600000*3600000,NEW.profile,NEW.provider,COALESCE(NEW.account,''),NEW.model,NEW.kind,1,NEW.outcome<>'ok',COALESCE(NEW.input_tokens,0),COALESCE(NEW.cached_input_tokens,0),COALESCE(NEW.cache_creation_tokens,0),COALESCE(NEW.output_tokens,0),COALESCE(NEW.reasoning_tokens,0)) ON CONFLICT(hour_ms,profile,provider,account,model,kind) DO UPDATE SET calls=calls+1,errors=errors+excluded.errors,input_tokens=input_tokens+excluded.input_tokens,cached_input_tokens=cached_input_tokens+excluded.cached_input_tokens,cache_creation_tokens=cache_creation_tokens+excluded.cache_creation_tokens,output_tokens=output_tokens+excluded.output_tokens,reasoning_tokens=reasoning_tokens+excluded.reasoning_tokens; END;"

const backfill =
  "INSERT OR IGNORE INTO usage_hours SELECT finished_ms/3600000*3600000,profile,provider,COALESCE(account,''),model,kind,COUNT(*),SUM(outcome<>'ok'),COALESCE(SUM(input_tokens),0),COALESCE(SUM(cached_input_tokens),0),COALESCE(SUM(cache_creation_tokens),0),COALESCE(SUM(output_tokens),0),COALESCE(SUM(reasoning_tokens),0) FROM provider_requests WHERE session IN (SELECT id FROM sessions WHERE stage<>'importing') GROUP BY 1,2,3,4,5,6;"

/// Backfills `usage_hours` from the rows that exist, once, then the trigger
/// keeps it as rows are written. The backfill and the trigger go in one
/// transaction, so the totals are never half built: the trigger's presence is
/// the marker, and an interrupted start does it again. A session deleted
/// before this ran has no rows to count, and its use is not in the totals.
pub fn run(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use installed <- result.try(store.one(
        db,
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='trigger' AND name='provider_requests_usage')",
        [],
        decode.field(0, sqlight.decode_bool(), decode.success),
        "schema unreadable",
      ))
      case installed {
        False -> store.exec(db, backfill <> trigger)
        True -> Ok(Nil)
      }
    })
  })
}
