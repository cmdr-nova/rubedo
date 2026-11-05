//// A moved session's bot with its channels, people, cursors and refs.

import albedo/transfer.{Table}

const scope = "session IN (SELECT id FROM transfer_scope)"

const bots =
  "bot IN (SELECT id FROM discord_bots WHERE session IN (SELECT id FROM transfer_scope))"

pub fn adapter() -> transfer.Adapter {
  transfer.declare(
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
  )
}
