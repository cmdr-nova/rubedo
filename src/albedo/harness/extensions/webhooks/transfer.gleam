//// Webhook permissions, hooks and deliveries of moved sessions.

import albedo/transfer.{Table}

const scope = "session IN (SELECT id FROM transfer_scope)"

const hooks =
  "hook IN (SELECT id FROM webhook_hooks WHERE session IN (SELECT id FROM transfer_scope))"

pub fn adapter() -> transfer.Adapter {
  transfer.declare(
    "webhooks",
    [
      Table("webhook_permissions", 1, scope, ["sessions"]),
      Table("webhook_hooks", 1, scope, ["sessions"]),
      Table("webhook_deliveries", 1, hooks, ["webhook_hooks"]),
    ],
    [],
  )
}
