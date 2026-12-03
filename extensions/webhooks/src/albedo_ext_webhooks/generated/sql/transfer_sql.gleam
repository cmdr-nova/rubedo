import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo_ext_webhooks/transfer/sql/hook_scope.sql
pub const hook_scope =
  "hook IN (SELECT id FROM webhook_hooks WHERE session IN (SELECT id FROM transfer_scope))"

/// Generated from src/albedo_ext_webhooks/transfer/sql/mark_imported.sql
pub type MarkImportedRow {
  MarkImportedRow(id: String, name: String, enabled: Int)
}

/// Generated from src/albedo_ext_webhooks/transfer/sql/mark_imported.sql
pub fn mark_imported(
  db db: sqlight.Connection,
  unusable unusable: String,
  sessions sessions: String,
) -> Result(List(MarkImportedRow), String) {
  albedo_sqlite.rows(
    "UPDATE webhook_hooks SET secret=@unusable,secret_ref=@unusable WHERE session IN (SELECT value FROM json_each(@sessions)) RETURNING id,name,enabled",
    on: db,
    with: [sqlight.text(unusable), sqlight.text(sessions)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use name <- decode.field(1, decode.string)
      use enabled <- decode.field(2, decode.int)
      decode.success(MarkImportedRow(id:, name:, enabled:))
    },
  )
}
