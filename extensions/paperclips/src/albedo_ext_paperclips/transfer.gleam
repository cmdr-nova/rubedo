//// Vents filed by moved sessions.
////
//// `paperclips.session` and `paperclips.resolved_by` carry no foreign-key
//// cascade on `sessions` and the extension declares no `CleanPlugin`, so rows
//// outlive session deletion and HTTP-created vents can have `session = None`.
//// `transfer.session_scope` matches only `session IN (SELECT id FROM
//// transfer_scope)`, so `session = None` rows stay on the source daemon while
//// vents filed by moved sessions carry their `session` (and remap `cwd`).

import albedo_sdk/transfer.{RowId, Shift, Table}

pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "paperclips",
      [Table("paperclips", 1, transfer.session_scope)],
      [],
    ),
    shifts: [Shift("paperclips", "id", RowId("paperclips"))],
    workspaces: [#("paperclips", "cwd")],
  )
}
