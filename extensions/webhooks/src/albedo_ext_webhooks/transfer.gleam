//// Webhook permissions, hooks and deliveries of moved sessions, and the
//// source's hooks a move retires.

import albedo_ext_webhooks/generated/sql/transfer_sql
import albedo_ext_webhooks/ledger as hooks
import albedo_sdk/credentials
import albedo_sdk/storage
import albedo_sdk/transfer.{Table}
import albedo_sdk/webhook_address as webhook_intake
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "webhooks",
      [
        Table("webhook_permissions", 1, transfer.session_scope),
        Table("webhook_hooks", 1, transfer.session_scope),
        Table("webhook_deliveries", 1, transfer_sql.hook_scope),
      ],
      [
        transfer.Excluded(
          "webhook_upgrades",
          "which upgrades this home's deliveries had; an import is settled as it goes live",
        ),
      ],
    ),
    // The archive carries no key: `secret` becomes a reference to no key.
    // Anyone who reads the archive knows that value, and a build from before
    // staged references would sign with it, so the hook also leaves turned
    // off. (Such a build also refuses the archive, whose `secret_ref` column
    // it lacks; the flag does not rely on that.)
    redacted: [#("webhook_hooks", "secret"), #("webhook_hooks", "secret_ref")],
    disabled: [#("webhook_hooks", "enabled")],
    rewrites: [
      // A source from before staged references exports its key, so the
      // import replaces it too, with a reference to no key that `activate`
      // marks as one.
      transfer.Rewrite("webhook_hooks", "secret", fn(_, _) {
        Ok(<<credentials.unusable():utf8>>)
      }),
    ],
    bindings:,
    disarm:,
    occurrences:,
    refuse:,
    activate:,
  )
}

/// Gives the imported deliveries the letters this daemon's own have: an
/// older daemon posted them unfiled, or kept them before its inbox existed.
/// Marks each imported hook's key as the reference to no key the import
/// wrote, and names the hooks to set up again here. This daemon names them,
/// so a move from a build that did not list them still shows them.
fn activate(
  context: transfer.Activation,
  connection: sqlight.Connection,
) -> Result(List(String), String) {
  use _ <- result.try(hooks.settle(
    context.storage,
    connection,
    context.inbox,
    Some(context.sessions),
  ))
  use imported <- result.map(transfer_sql.mark_imported(
    db: connection,
    sessions: json.to_string(json.array(context.sessions, json.string)),
    unusable: credentials.unusable(),
  ))
  // The id tells apart hooks of one name in different moved sessions,
  // which the move's report would otherwise merge.
  list.map(imported, fn(hook) {
    let named = "webhook " <> hook.name <> " (" <> hook.id <> ")"
    case hook.enabled {
      1 -> named <> ": rotate its secret here; it refuses deliveries until then"
      _ ->
        named
        <> ": rotate its secret and turn it on here; it refuses deliveries until then"
    }
  })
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
        // The move carries no signing key, so the hook refuses deliveries
        // on the target until one is set there.
        detail: "webhook "
          <> hook.name
          <> " · rotate its secret and turn it on on the target; it refuses deliveries until then",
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
  case arrival.kind == transfer.Webhook {
    False -> Ok(None)
    True ->
      hooks.refuse_delivery(db, arrival.id)
      |> result.map(
        option.map(_, fn(name) { "A delivery to webhook " <> name }),
      )
  }
}
