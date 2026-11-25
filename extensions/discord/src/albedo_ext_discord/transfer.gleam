//// A moved session's bot with its channels, people, cursors and refs, and
//// the source's bot a move turns off.

import albedo_ext_discord/generated/sql/transfer_sql
import albedo_ext_discord/ledger as discord
import albedo_ext_discord/manager
import albedo_sdk/storage
import albedo_sdk/transfer.{Table}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub fn adapter(gateway: manager.Manager) -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "discord",
      [
        Table("discord_memory_epochs", 1, transfer.session_scope),
        Table("discord_bots", 1, transfer.session_scope),
        Table("discord_channels", 1, transfer_sql.bot_scope),
        Table("discord_allowed", 1, transfer_sql.bot_scope),
        Table("discord_requests", 1, transfer_sql.bot_scope),
        Table("discord_cursors", 1, transfer_sql.bot_scope),
        Table("discord_channel_refs", 1, transfer_sql.bot_scope),
        Table("discord_message_refs", 1, transfer_sql.bot_scope),
        Table("discord_memory_routes", 1, transfer.session_scope),
      ],
      [],
    ),
    bindings:,
    disarm: fn(db, binding) { disarm(gateway, db, binding) },
    refuse: fn(db, arrival) { refuse(gateway, db, arrival) },
  )
}

/// The enabled bots of `sessions`, each with the channels it sees.
fn bindings(
  context: transfer.BindingsContext,
) -> Result(List(transfer.Binding), String) {
  use found <- result.try(discord.armed(context.storage, context.sessions))
  Ok(
    list.map(found, fn(found) {
      let #(bot, channels) = found
      let seen = case channels {
        [] -> "no channels"
        channels -> string.join(channels, ", ")
      }
      transfer.Binding(
        kind: transfer.discord,
        id: bot.id,
        session: bot.session,
        label: bot.name,
        detail: bot.name <> " · " <> seen,
        old_url: None,
        new_url: None,
        locate: None,
      )
    }),
  )
}

/// Turns the session's bot off here and stops it.
fn disarm(
  gateway: manager.Manager,
  db: storage.Storage,
  binding: transfer.Binding,
) -> Result(Nil, String) {
  retire(gateway, db, binding.session) |> result.replace(Nil)
}

/// A discord message a moved session refused turns its bot off here; named
/// the first time.
fn refuse(
  gateway: manager.Manager,
  db: storage.Storage,
  arrival: transfer.Arrival,
) -> Result(Option(String), String) {
  case arrival.kind == transfer.Discord {
    False -> Ok(None)
    True ->
      retire(gateway, db, arrival.session)
      |> result.map(
        option.map(_, fn(bot) { "A message to discord bot " <> bot }),
      )
  }
}

fn retire(
  gateway: manager.Manager,
  db: storage.Storage,
  session: String,
) -> Result(Option(String), String) {
  use retired <- result.try(discord.retire(db, session))
  case retired {
    Some(_) -> manager.reconcile(gateway)
    None -> Nil
  }
  Ok(retired)
}
