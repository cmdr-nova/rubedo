//// A moved session's bot with its channels, people, cursors and refs, and
//// the source's bot a move turns off.

import albedo/daemon/store
import albedo/harness/extensions/discord/ledger as discord
import albedo/harness/extensions/discord/manager
import albedo/harness/sdk/letter as mail_value
import albedo/transfer.{Table}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const scope = "session IN (SELECT id FROM transfer_scope)"

const bots =
  "bot IN (SELECT id FROM discord_bots WHERE session IN (SELECT id FROM transfer_scope))"

pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "discord",
      [
        Table("discord_bots", 1, scope, ["sessions"]),
        Table("discord_channels", 1, bots, ["discord_bots"]),
        Table("discord_allowed", 1, bots, ["discord_bots"]),
        Table("discord_requests", 1, bots, ["discord_bots"]),
        Table("discord_cursors", 1, bots, ["discord_bots"]),
        Table("discord_channel_refs", 1, bots, ["discord_bots"]),
        Table("discord_message_refs", 1, bots, ["discord_bots"]),
      ],
      [],
    ),
    bindings:,
    disarm:,
    refuse:,
  )
}

/// The enabled bots of `sessions`, each with the channels it sees.
fn bindings(
  db: store.Store,
  sessions: List(String),
) -> Result(List(transfer.Binding), String) {
  use found <- result.try(discord.armed(db, sessions))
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
fn disarm(db: store.Store, binding: transfer.Binding) -> Result(Nil, String) {
  retire(db, binding.session) |> result.replace(Nil)
}

/// A discord message a moved session refused turns its bot off here; named
/// the first time.
fn refuse(
  db: store.Store,
  arrival: transfer.Arrival,
) -> Result(Option(String), String) {
  let events = [
    mail_value.kind_name(mail_value.Event(mail_value.AfterTool)),
    mail_value.kind_name(mail_value.Event(mail_value.AfterTurn)),
  ]
  case list.contains(events, arrival.kind) {
    False -> Ok(None)
    True ->
      retire(db, arrival.session)
      |> result.map(
        option.map(_, fn(bot) { "A message to discord bot " <> bot }),
      )
  }
}

fn retire(db: store.Store, session: String) -> Result(Option(String), String) {
  use retired <- result.try(discord.retire(db, session))
  case retired {
    Some(_) -> manager.reconcile()
    None -> Nil
  }
  Ok(retired)
}
