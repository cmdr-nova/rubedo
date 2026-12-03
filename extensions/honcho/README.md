# albedo_ext_honcho

`albedo_ext_honcho` syncs enrolled conversations to Honcho and recalls human
peer memories on user prompts. Off by default, requires nothing, declares
`Selection`, `History`, and `Sessions`, and creates `honcho_bindings`,
`honcho_boundaries`, `honcho_discord_jobs`, `honcho_fork_runs`, `honcho_forks`,
`honcho_outbox`, `honcho_owner_epochs`, and `honcho_receipts`.

- [`albedo_ext_honcho.gleam`](src/albedo_ext_honcho.gleam) exports `extension()`
  and `with_discord()` (wired in
  [`extensions.gleam`](../../apps/albedo/src/albedo/composition/extensions.gleam)).
- [`config.gleam`](src/albedo_ext_honcho/config.gleam),
  [`sign_in.gleam`](src/albedo_ext_honcho/sign_in.gleam), and
  [`oauth.gleam`](src/albedo_ext_honcho/oauth.gleam) manage settings (`honcho`:
  `workspace`, `humanPeer`, `assistantPeer`, optional `endpoint`), device OAuth
  login, and single-use refresh token rotation under the settings lock (or
  `honcho.apiKey` in `creds.json`). Give each daemon its own sign-in.

## Enrollment and operator commands

[`delivery.gleam`](src/albedo_ext_honcho/delivery.gleam) binds new sessions when
their prepared composition enters service, recording the transcript boundary.
[`operator.gleam`](src/albedo_ext_honcho/operator.gleam) serves `/honcho`
actions on `/extensions/honcho/sessions/{session_id}`:

- `/honcho backfill`: queues earlier transcript messages (skipping legacy turns
  without saved original text) using a durable scan cursor.
- `/honcho bind`: re-binds after a destination change or session move (moves
  leave bindings on the source daemon).
- `/honcho retry` and `/honcho resend`: retries paused delivery safely (checking
  for existing receipt by source key) or authorizes a potentially duplicate
  send.
- `/honcho clone` and `/honcho cancel-clone`: copies fork parent history via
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
  Unicode scalars as a hidden note (shown via **Honcho observations** in web
  settings or `/v` in the TUI).
- [`honcho.py`](../../python/albedo_plugins/honcho.py) and
  [`client.gleam`](src/albedo_ext_honcho/client.gleam) expose
  `await honcho.status()` and `await honcho.ask(question)` (3 s connect / 60 s
  total timeout).

## Discord senders and audiences

When attached to a Discord bot, each channel, DM, and thread uses a separate
Honcho peer per `(bot, credentials, channel, user_id)` and supports
`!recall <question>` directly in Discord. While a bot is attached, ordinary
transcript export, operator recall, and `honcho.ask` pause so operator memory
does not leak into shared channels. Attaching keeps the session's existing
transcript and notes. Run `/honcho bind` after detaching a bot to resume. See
[Discord extension](../discord/README.md).

## Related pages

- [Discord extension](../discord/README.md)
- [Hooks](../../robot-docs/hooks.md)
- [Outbound network routes](../../robot-docs/network.md)
- [All robot docs](../../robot-docs/README.md)
