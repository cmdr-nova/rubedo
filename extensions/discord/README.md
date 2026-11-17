# albedo_ext_discord

`albedo_ext_discord` connects session-owned Discord bots and delivers permitted
messages and reactions to session inboxes.

- [`extension`](src/albedo_ext_discord.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_discord/extension.gleam) starts the gateway
  manager and returns its HTTP service, transfer adapter, and Python routes.
- The [Python binding](../../python/albedo_plugins/discord.py) exposes
  `discord.send`, `dm`, `history`, `react`, `channels`, and `status`.
- [`service`](src/albedo_ext_discord/service.gleam) manages bots and delivery
  settings. [`ledger`](src/albedo_ext_discord/ledger.gleam) owns saved bot state
  and session cleanup.

See [the discord reference](../../robot-docs/discord.md).
