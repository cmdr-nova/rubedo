//// Rename the reasoning effort sessions saved as Antigravity's `extra-low`
//// to `minimal`, the level `types.Effort` names it, once per home. Profiles'
//// saved efforts are renamed with the other profile upgrades in
//// `account_migration`.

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
        "SELECT 1 FROM migrations WHERE name='effort_names'",
        [],
        decode.dynamic,
      ))
      case applied {
        [_, ..] -> Ok(Nil)
        [] -> {
          use _ <- result.try(store.exec(
            db,
            "UPDATE sessions SET effort='minimal' WHERE effort='extra-low';",
          ))
          store.run(
            db,
            "INSERT OR IGNORE INTO migrations(name, applied_at) VALUES('effort_names', ?)",
            [sqlight.int(albedo_clock.system_seconds())],
          )
        }
      }
    })
  })
}
