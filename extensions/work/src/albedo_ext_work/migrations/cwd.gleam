//// Existing workspace column and index upgrade for the work ledger.

import albedo_ext_work/generated/sql/migrations/cwd_sql
import gleam/result
import sqlight

pub fn apply(db: sqlight.Connection) -> Result(Nil, String) {
  use _ <- result.try(cwd_sql.add_cwd(db:))
  cwd_sql.create_work_cwd_index(db: db)
}
