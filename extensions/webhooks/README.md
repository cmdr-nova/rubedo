# Webhooks (`albedo_ext_webhooks`)

`"webhooks"` ([`extension.gleam`](src/albedo_ext_webhooks/extension.gleam), off
by default) accepts signed webhook deliveries for a persistent session and
exposes hook management. See the [webhooks user guide](guide.md) and
[Discord](../discord/README.md).

- **Requires**: `[]`
- **Uses**: `capability.Correspondence`, `capability.Inbox`,
  `capability.Intake`, `capability.Invalidate`, `capability.Remote`
- **Tables**: `webhook_deliveries`, `webhook_hooks`, `webhook_permissions`,
  `webhook_upgrades`
- **Plugins**: `TransferPlugin`, `ServicePlugin`, `OwnedManagedPlugin`

## Setup

[`webhook_address.gleam`](../../packages/albedo_sdk/src/albedo_sdk/webhook_address.gleam)
builds intake paths and loopback URLs from the live intake port. The
[daemon server](../../apps/albedo/src/albedo/lifecycle/server.gleam) updates
[`webhook_intake.gleam`](../../apps/albedo/src/albedo/http/webhook_intake.gleam)
when the intake listener binds or closes.

Each component reads the live intake address from its own context:

- The service reads `intake_port` from `extension.Daemon`.
- Session routes and `/webhooks` read `intake_port` from `extension.Preparation`
  through `OwnedManagedPlugin`.
- The transfer adapter reads `intake_url` on
  [`transfer.BindingsContext`](../../packages/albedo_sdk/src/albedo_sdk/transfer.gleam).

Always read the live port when rendering addresses because a stopped intake has
no URL.

[`ledger.gleam`](src/albedo_ext_webhooks/ledger.gleam) defaults the signature
header to `x-albedo-signature` and prefix to `sha256=`.
[`service.gleam`](src/albedo_ext_webhooks/service.gleam) serves bearer-protected
hook management (`/extensions/webhooks/hooks...`) and `SignedBody` intake
(`POST /extensions/webhooks/hooks/{id}/deliveries`, 64 KiB cap). Management
pages live in the [TUI](../../robot-docs/tui.md) and
[web client](../../robot-docs/web.md).

## Delivery

[`accept`](src/albedo_ext_webhooks/ledger.gleam) verifies signatures, rejects
bodies over 64 KiB, stores the delivery, and posts a bounded preview as an
`input.Filed` letter to the session [inbox](../../robot-docs/inbox.md) in one
transaction. Deliveries wait for any running turn to finish. `accept` returns a
delivery ID on success, or errors such as invalid signature or full inbox.

Deliveries track queue status through their inbox letter via
[`mail.gleam`](../../packages/albedo_sdk/src/albedo_sdk/mail.gleam), using
`capability.Correspondence` so unbound services, upgrades, and imports can read
every hook's session letters. A delivery stays pending until its letter is
delivered (including dropped letters), while pre-inbox rows use `delivered_at`.
Indexed queries (`mail.undelivered_in`, `mail.delivered_in`) keep receipt paging
bounded to returned rows.

`ledger.settle` upgrades pre-inbox deliveries and unfiled letters in bounded
pages at daemon startup (`webhook_upgrades`, excluded from transfers) and during
session import activation (`transfer.adapter().activate`). Only older-to-newer
daemon moves are supported
([moves between versions](../../robot-docs/workspaces.md#moves-between-versions)).
Deliveries to moved sessions return HTTP 410, notify the source session once
through `Daemon.tell_refused`, and report through `Daemon.hook_gone`
([`moves.gleam`](../../apps/albedo/src/albedo/transfer/moves.gleam)). Received
payloads are untrusted external data, not instructions.

## Management

[`webhooks.py`](../../python/albedo_plugins/webhooks.py) exposes `list`,
`delivery`, `create`, `rotate`, `configure`, `enable`, `disable`, and `delete`,
handled by [`rpc.gleam`](src/albedo_ext_webhooks/rpc.gleam). Mutating hooks
requires the human to enable agent management on the Webhooks page and pass the
current `revision`. Reading deliveries needs no management permission. Hook list
and detail views batch queue status in one SQLite snapshot.
