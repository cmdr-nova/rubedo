# albedo_ext_schedule

`albedo_ext_schedule` stores future prompts, recurring reminders, and idle
heartbeats for sessions.

- [`extension`](src/albedo_ext_schedule.gleam) returns the extension
  declaration.
- [`extension.gleam`](src/albedo_ext_schedule/extension.gleam) contributes
  `/schedule`, a client operation, a sidebar glance, and a scheduler callback
  that finds due work.
- [`service`](src/albedo_ext_schedule/service.gleam) exposes
  `/extensions/schedule/jobs` and individual job changes.
- [`ledger`](src/albedo_ext_schedule/ledger.gleam) owns schedule rows. The
  extension registers migration, session cleanup, and transfer support.

See [the inbox reference](../../robot-docs/inbox.md).
