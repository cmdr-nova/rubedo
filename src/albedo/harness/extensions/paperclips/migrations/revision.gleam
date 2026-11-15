import albedo/harness/sdk/storage
import sqlight

pub fn apply(db: sqlight.Connection) -> Result(Nil, String) {
  storage.add_columns(db, "paperclips", [
    #("revision", "INTEGER NOT NULL DEFAULT 1"),
  ])
}
