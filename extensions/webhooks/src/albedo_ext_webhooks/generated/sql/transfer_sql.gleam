/// Generated from src/albedo_ext_webhooks/transfer/sql/hook_scope.sql
pub const hook_scope =
  "hook IN (SELECT id FROM webhook_hooks WHERE session IN (SELECT id FROM transfer_scope))"
