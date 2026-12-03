import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo_ext_discord/transfer/sql/bot_scope.sql
pub const bot_scope =
  "bot IN (SELECT id FROM discord_bots WHERE session IN (SELECT id FROM transfer_scope))"

/// Generated from src/albedo_ext_discord/transfer/sql/mark_imported.sql
pub type MarkImportedRow {
  MarkImportedRow(id: String, name: String)
}

/// Generated from src/albedo_ext_discord/transfer/sql/mark_imported.sql
pub fn mark_imported(
  db db: sqlight.Connection,
  unusable unusable: String,
  sessions sessions: String,
) -> Result(List(MarkImportedRow), String) {
  albedo_sqlite.rows(
    "UPDATE discord_bots SET token=@unusable,token_ref=@unusable WHERE session IN (SELECT value FROM json_each(@sessions)) RETURNING id,name",
    on: db,
    with: [sqlight.text(unusable), sqlight.text(sessions)],
    expecting: {
      use id <- decode.field(0, decode.string)
      use name <- decode.field(1, decode.string)
      decode.success(MarkImportedRow(id:, name:))
    },
  )
}
