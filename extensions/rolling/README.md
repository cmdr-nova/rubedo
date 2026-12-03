# Rolling compaction (`albedo_ext_rolling`)

`"rolling"` ([`extension.gleam`](src/albedo_ext_rolling/extension.gleam), on by
default) provides incremental conversation summaries paired with a recent-user
recap and verbatim tail.
[`albedo_rolling`](../../packages/albedo_rolling/README.md) owns the strategy
implementation, tables, and default settings.

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]` (owned by `albedo_rolling`)
- **Plugins**: `SettingsPlugin`, `TransferPlugin`, `CompactionPlugin`,
  `MigrationPlugin` (`rolling_observation`), `CleanPlugin`, `FollowPlugin`

`configured_extension` accepts an explicit `rolling.Config` for embedders
without saved settings. Rolling stores a summary keyed by fingerprints of the
covered user messages so cuts survive provider switches and transfers. The
`FollowPlugin` clears saved rolling state on transcript rewinds inside the same
transaction so replaying identical prompts does not resurrect invalidated
replies.

See [compaction](../../robot-docs/compaction.md).
