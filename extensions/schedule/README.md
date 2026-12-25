# Schedule (`albedo_ext_schedule`)

`"schedule"` ([`extension.gleam`](src/albedo_ext_schedule/extension.gleam), on
by default) stores future prompts, recurring reminders, and idle heartbeats for
sessions.

- **Requires**: `[]`
- **Uses**: `capability.Invalidate`
- **Tables**: `schedules`
- **Plugins**: `TransferPlugin`, `ClientPlugin` (`/schedule`), `ServicePlugin`,
  `CommandPlugin` (`/schedule`), `GlancePlugin`, `MigrationPlugin`,
  `SchedulePlugin`

[`service.gleam`](src/albedo_ext_schedule/service.gleam) serves `GET` and `POST`
on `/extensions/schedule/jobs` and `GET`, `PATCH`, and `DELETE` on
`/extensions/schedule/jobs/{id}`. `extension.gleam`'s `due` callback finds due
schedules for the core dispatcher, and
[`ledger.gleam`](src/albedo_ext_schedule/ledger.gleam) owns schedule storage,
migration, and transfer state (session deletion cascades via
`schedules.session REFERENCES sessions(id) ON DELETE CASCADE`).

Creating a schedule checks the session's standing on the writer. A missing,
importing, or moved session answers `404 not_found`. A job that still reaches a
moved session, such as one written before the move, never runs on this daemon.
Its due time posts a note that names where the session went. Invalid input
answers `400`. Optional integers accept `null`, and invalidation URLs
percent-encode the session ID.

See [inbox](../../robot-docs/inbox.md).

The release inventory reports due and future durable occurrences separately. The
registry owns dispatch and its running-work barrier; a future recurring job is
not an in-flight delivery. The observation is not a promotion proof.
