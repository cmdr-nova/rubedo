//// Pre-upgrade copies of the database: the image migrations' own, and the
//// copies taken before breaking migrations.

import albedo/daemon/disk
import albedo/harness/sdk/migration
import albedo/harness/sdk/store
import albedo_file
import gleam/list
import gleam/result
import gleam/string
import sqlight

/// Deletes all but the newest `count` copies in `directory` named
/// `<prefix><ms>.sqlite`, and any unfinished `<prefix>*.partial` a crash left.
/// Only finished copies count toward `count`. Their names carry a millisecond
/// time of the same width, so the newest sort last.
pub fn keep_newest(directory: String, prefix: String, count: Int) -> Nil {
  case disk.names(directory) {
    Error(_) -> Nil
    Ok(names) -> {
      let ours = list.filter(names, string.starts_with(_, prefix))
      ours
      |> list.filter(string.ends_with(_, migration.partial_suffix))
      |> list.each(fn(name) { albedo_file.delete(directory <> "/" <> name) })
      ours
      |> list.filter(string.ends_with(_, ".sqlite"))
      |> list.sort(string.compare)
      |> list.reverse
      |> list.drop(count)
      |> list.each(fn(name) { albedo_file.delete(directory <> "/" <> name) })
    }
  }
}

pub fn image_store(ledger: store.Store, backup: String) -> Result(Nil, String) {
  case albedo_file.is_regular(backup) {
    True -> Ok(Nil)
    False -> {
      albedo_file.ensure_parent(backup)
      store.query(ledger, fn(db) {
        store.run(db, "VACUUM INTO ?", [sqlight.text(backup)])
      })
      |> result.map_error(fn(e) { "image store backup failed: " <> e })
    }
  }
}
