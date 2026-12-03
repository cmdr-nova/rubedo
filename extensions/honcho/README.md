# albedo_ext_honcho

`albedo_ext_honcho` syncs enrolled conversations to Honcho and recalls human
peer memories on user prompts. The `honcho` extension is off by default, has no
extension dependencies, declares `Selection`, `History`, `Sessions`, and
`Providers`, and creates `honcho_bindings`, `honcho_boundaries`,
`honcho_discord_jobs`, `honcho_fork_runs`, `honcho_forks`, `honcho_outbox`,
`honcho_owner_epochs`, and `honcho_receipts`.

- [`albedo_ext_honcho.gleam`](src/albedo_ext_honcho.gleam) exports `extension()`
  with zero arguments. At startup, `start` registers `peers.discord_memory()`
  and looks up `peers.discord_gateway()` through
  [`albedo_sdk/peers`](../../packages/albedo_sdk/src/albedo_sdk/peers.gleam).
- [`config.gleam`](src/albedo_ext_honcho/config.gleam),
  [`sign_in.gleam`](src/albedo_ext_honcho/sign_in.gleam), and
  [`oauth.gleam`](src/albedo_ext_honcho/oauth.gleam) manage settings (`honcho`:
  `workspace`, `humanPeer`, `assistantPeer`, optional `endpoint`), device OAuth
  login, and single-use refresh token rotation under a file lock. They also read
  `honcho.apiKey` from `creds.json`. Give each daemon its own sign-in.

## Enrollment and operator commands

[`delivery.gleam`](src/albedo_ext_honcho/delivery.gleam) binds new sessions and
records the transcript boundary when their prepared composition enters service.
[`operator.gleam`](src/albedo_ext_honcho/operator.gleam) serves `/honcho`
actions on `/extensions/honcho/sessions/{session_id}`:

- `/honcho backfill` queues earlier transcript messages (skipping legacy turns
  without saved original text) using a durable scan cursor.
- `/honcho bind` re-binds after a destination change or session move (moves
  leave bindings on the source daemon).
- `/honcho retry` and `/honcho resend` either retry paused delivery after
  checking for an existing receipt by source key, or authorize a potentially
  duplicate send.
- `/honcho clone` and `/honcho cancel-clone` copy fork parent history through
  [`forks.gleam`](src/albedo_ext_honcho/forks.gleam) using captured checkpoint
  maps, preserving the child's stable ID and passing
  `reasoning.enabled = false`.

Disabling Honcho for a session revokes its local binding, and re-enabling starts
from a fresh boundary. Rewinding drops unsent parts past the cut.

## Delivery, recall, and Python binding

- [`worker.gleam`](src/albedo_ext_honcho/worker.gleam) delivers queued text
  split at 25,000 Unicode scalars per part, one part at a time outside the
  database.
- A prompt hook queries the human peer on user prompts and adds up to 4,000
  Unicode scalars as a hidden note. **Honcho observations** in web settings or
  `/v` in the TUI display that note.
- [`honcho.py`](../../python/albedo_plugins/honcho.py) and
  [`client.gleam`](src/albedo_ext_honcho/client.gleam) expose
  `await honcho.status()` and `await honcho.ask(question)` (3-second connect
  timeout and 60-second total timeout).

## Discord senders and audiences

[`albedo_ext_honcho.gleam`](src/albedo_ext_honcho.gleam) connects to Discord at
runtime through
[`albedo_sdk/peers`](../../packages/albedo_sdk/src/albedo_sdk/peers.gleam)
instead of wiring in
[`extensions.gleam`](../../apps/albedo/src/albedo/composition/extensions.gleam).
Startup registers `peers.discord_memory()` (`DiscordMemory`) so a Discord
extension can call `capture` and `wake`, and looks up `peers.discord_gateway()`
(`DiscordGateway`) to check bot attachment (`attachment`), verify reply
permission (`allowed`), and send `!recall` answers (`reply`). When no gateway
peer is registered, sessions appear unattached and Discord delivery fails with
`"Discord is unavailable"`.

When attached to a Discord bot, each channel, DM, and thread uses a separate
Honcho peer per `(bot, credentials, channel, user_id)` and supports
`!recall <question>` directly in Discord. While a bot is attached, ordinary
transcript export, operator recall, and `honcho.ask` pause so operator memory
does not leak into shared channels. Attaching keeps the session's existing
transcript and notes. Run `/honcho bind` after detaching a bot to resume.

See [Discord extension](../discord/README.md).

## Related pages

- [Discord extension](../discord/README.md)
- [Hooks](../../robot-docs/hooks.md)
- [Outbound network routes](../../robot-docs/network.md)
- [All robot docs](../../robot-docs/README.md)
