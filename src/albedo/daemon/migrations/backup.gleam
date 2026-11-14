//// Existing VACUUM INTO backup behavior for image migrations.

import albedo/harness/sdk/file
import albedo/harness/sdk/store
import gleam/result
import sqlight

pub fn image_store(ledger: store.Store, backup: String) -> Result(Nil, String) {
  case file.is_regular(backup) {
    True -> Ok(Nil)
    False -> {
      file.ensure_parent(backup)
      store.query(ledger, fn(db) {
        store.run(db, "VACUUM INTO ?", [sqlight.text(backup)])
      })
      |> result.map_error(fn(e) { "image store backup failed: " <> e })
    }
  }
}
