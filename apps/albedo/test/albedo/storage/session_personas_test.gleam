//// Runtime kernels can prepare without a conversation row. Distinguish that
//// absence from a broken storage query without starting a kernel or daemon.

import albedo/storage/session_personas
import albedo_sqlite
import gleam/option.{None}
import gleeunit/should
import sqlight

pub fn unrecorded_runtime_has_no_persona_but_storage_errors_propagate_test() -> Nil {
  let assert Ok(db) = sqlight.open(":memory:")
  let broken = session_personas.read_in(db, "unrecorded")
  let assert Ok(Nil) =
    albedo_sqlite.exec(
      "CREATE TABLE sessions(id TEXT PRIMARY KEY, persona_snapshot TEXT);",
      on: db,
    )
  let unrecorded = session_personas.read_in(db, "unrecorded")
  let assert Ok(Nil) = albedo_sqlite.close(db)
  should.be_error(broken)
  should.equal(unrecorded, Ok(None))
}
