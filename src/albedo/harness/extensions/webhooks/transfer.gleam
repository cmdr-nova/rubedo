//// Webhook permissions, hooks and deliveries of moved sessions, and the
//// source's hooks a move retires.

import albedo/harness/extensions/webhooks/ledger as hooks
import albedo/harness/sdk/input
import albedo/harness/sdk/letter as mail_value
import albedo/harness/sdk/storage
import albedo/harness/sdk/webhook_address as webhook_intake
import albedo/transfer.{Table}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

const scope = "session IN (SELECT id FROM transfer_scope)"

const scoped_hooks =
  "hook IN (SELECT id FROM webhook_hooks WHERE session IN (SELECT id FROM transfer_scope))"

pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "webhooks",
      [
        Table("webhook_permissions", 1, scope, ["sessions"]),
        Table("webhook_hooks", 1, scope, ["sessions"]),
        Table("webhook_deliveries", 1, scoped_hooks, ["webhook_hooks"]),
      ],
      [
        transfer.Excluded(
          "webhook_upgrades",
          "which upgrades this home's deliveries had; an import is settled as it goes live",
        ),
      ],
    ),
    bindings:,
    disarm:,
    occurrences:,
    refuse:,
    activate:,
  )
}

/// Gives the imported deliveries the letters this daemon's own have: an
/// older daemon posted them unfiled, or kept them before its inbox existed.
fn activate(
  db: storage.Storage,
  inbox: input.Inbox,
  connection: sqlight.Connection,
  sessions: List(String),
) -> Result(Nil, String) {
  hooks.settle(db, connection, inbox, Some(sessions))
}

/// The hooks of `sessions` that still take deliveries here, with their url
/// here and the route that answers their url on the target.
fn bindings(
  context: transfer.BindingsContext,
) -> Result(List(transfer.Binding), String) {
  use found <- result.try(hooks.for_sessions(context.storage, context.sessions))
  Ok(
    list.map(found, fn(hook) {
      transfer.Binding(
        kind: transfer.webhook,
        id: hook.id,
        session: hook.session,
        label: hook.name,
        detail: "webhook " <> hook.name,
        old_url: Some(
          context.intake_url(webhook_intake.delivery_path(hook.id))
          |> option.lazy_unwrap(fn() { webhook_intake.delivery_path(hook.id) }),
        ),
        new_url: None,
        locate: Some("/extensions/webhooks/hooks/" <> hook.id),
      )
    }),
  )
}

/// Answers the hook's deliveries here with 410 naming its url on the target.
fn disarm(
  db: storage.Storage,
  binding: transfer.Binding,
) -> Result(Nil, String) {
  hooks.retire(db, binding.id, option.unwrap(binding.new_url, ""))
}

/// Events the hooks of `sessions` accepted from `since_ms` on.
fn occurrences(
  db: storage.Storage,
  sessions: List(String),
  since_ms: Int,
) -> Result(List(transfer.Occurrence), String) {
  use events <- result.try(hooks.events_since(db, sessions, since_ms))
  Ok(
    list.map(events, fn(event) {
      let #(hook, key, delivery) = event
      transfer.Occurrence(transfer.webhook, hook, key, Some(delivery))
    }),
  )
}

/// A delivery a moved session refused retires its hook; named the first time.
fn refuse(
  db: storage.Storage,
  arrival: transfer.Arrival,
) -> Result(Option(String), String) {
  case arrival.kind == mail_value.kind_name(mail_value.Webhook) {
    False -> Ok(None)
    True ->
      hooks.refuse_delivery(db, arrival.id)
      |> result.map(
        option.map(_, fn(name) { "A delivery to webhook " <> name }),
      )
  }
}
