//// Carries a moved session's question sets to the destination daemon.

import albedo_sdk/transfer.{Table}

pub fn adapter() -> transfer.Adapter {
  transfer.declare(
    "questions",
    [Table("question_sets", 1, transfer.session_scope)],
    [],
  )
}
