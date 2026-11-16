//// Pre-upgrade copies of the database: the image migrations' own, and the
//// copies taken before breaking migrations.

import albedo/daemon/disk
import albedo/harness/sdk/file
import albedo/harness/sdk/store
import gleam/list
import gleam/result
import gleam/string
import sqlight

/// Deletes all but the newest `count` files in `directory` named
/// `<prefix><ms>.sqlite`. Their names carry a millisecond time of the same
/// width, so the newest sort last.
pub fn keep_newest(directory: String, prefix: String, count: Int) -> Nil {
  case disk.names(directory) {
    Error(_) -> Nil
    Ok(names) ->
      names
      |> list.filter(fn(name) {
        string.starts_with(name, prefix) && string.ends_with(name, ".sqlite")
      })
      |> list.sort(string.compare)
      |> list.reverse
      |> list.drop(count)
      |> list.each(fn(name) { file.delete(directory <> "/" <> name) })
  }
}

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
