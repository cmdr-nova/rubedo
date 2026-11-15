import albedo/harness/sdk/storage
import sqlight

pub fn apply(db: sqlight.Connection) -> Result(Nil, String) {
  storage.add_columns(db, "schedules", [
    #("revision", "INTEGER NOT NULL DEFAULT 1"),
    #("created_at", "TEXT"),
    #("updated_at", "TEXT"),
  ])
}
