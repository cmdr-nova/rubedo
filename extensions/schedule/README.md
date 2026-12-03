# Schedule (`albedo_ext_schedule`)

`"schedule"` ([`extension.gleam`](src/albedo_ext_schedule/extension.gleam), on
by default) stores future prompts, recurring reminders, and idle heartbeats for
sessions.

- **Requires**: `[]`
- **Uses**: `capability.History`, `capability.Invalidate`
- **Tables**: `schedules`
- **Plugins**: `TransferPlugin`, `ClientPlugin` (`/schedule`), `ServicePlugin`,
  `CommandPlugin` (`/schedule`), `GlancePlugin`, `MigrationPlugin`,
  `CleanPlugin`, `SchedulePlugin`

[`service.gleam`](src/albedo_ext_schedule/service.gleam) serves `GET` and `POST`
on `/extensions/schedule/jobs` and `GET`, `PATCH`, and `DELETE` on
`/extensions/schedule/jobs/{id}`. `extension.gleam`'s `due` callback finds due
schedules for the core dispatcher, and
[`ledger.gleam`](src/albedo_ext_schedule/ledger.gleam) owns schedule storage,
migration, session cleanup, and transfer state.

See [inbox](../../robot-docs/inbox.md).
