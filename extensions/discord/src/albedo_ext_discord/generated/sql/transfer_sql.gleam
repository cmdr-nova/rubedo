/// Generated from src/albedo_ext_discord/transfer/sql/bot_scope.sql
pub const bot_scope =
  "bot IN (SELECT id FROM discord_bots WHERE session IN (SELECT id FROM transfer_scope))"
