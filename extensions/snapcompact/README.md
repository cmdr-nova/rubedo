# Snapcompact (`albedo_ext_snapcompact`)

[The snapcompact package](src/albedo_ext_snapcompact.gleam) registers the
`"snapcompact"` compaction strategy and `"snapcompact-memory"` archive reader.

- `"snapcompact"`
  ([`extension.gleam`](src/albedo_ext_snapcompact/extension.gleam), off by
  default) requires `["snapcompact-memory"]`, owns `snapcompact_frames` and
  `snapcompact_archive`, and declares no capabilities (`uses: []`). It registers
  `SettingsPlugin`, `CompactionPlugin`, and a `FeaturePlugin` referencing
  `rolling`'s storage owner for text fallback. Its settings use `triggerPercent`
  (default 80), `tailPercent` (default 10), `archivePercent` (default 20), and
  optional `maxFrames` (capped at 80), enforcing
  `0 < tailPercent < triggerPercent < 100` and `0 < archivePercent < 100`.
- `"snapcompact-memory"` (`memory` in `extension.gleam`, on by default) has no
  extension dependencies (`requires: []`), owns `snapcompact_frames` and
  `snapcompact_archive`, and declares no capabilities (`uses: []`). It registers
  schema initialization, `TransferPlugin`, `CleanPlugin`
  (`extension_sql.delete_session`), `FollowPlugin`, `ToolPlugin`
  (`transcript.grep` and `transcript.read`), `FoldPlugin` (which exposes saved
  archive text to other strategies), and `FeaturePlugin(rolling.owner())`.
  `FollowPlugin` clears the session archive on `follow.Truncated` in the rewind
  transaction.

## Frames and archive normalization

Snapcompact reads only the request's `ImageLimits` (`VisionProfile`), never
provider or model names, falling back to `rolling` when images are disabled. It
expands tabs to 4 spaces, collapses carriage-return and line-feed runs, and
strips ANSI CSI and OSC sequences over Unicode scalars (replacing invalid bytes
with replacement characters). It then renders batches with `sdk/renderer`
(`albedo-render`, 30 s for the whole run, its report kept within 4 MiB) through
[`albedo_ports`](../../packages/albedo_ports/src/albedo_ports.gleam). Session
transfer carries saved archive text so the destination re-renders frames on
demand.

See [compaction](../../robot-docs/compaction.md).
