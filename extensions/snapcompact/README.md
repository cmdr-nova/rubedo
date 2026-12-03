# Snapcompact (`albedo_ext_snapcompact`)

[The snapcompact package](src/albedo_ext_snapcompact.gleam) registers the
`"snapcompact"` compaction strategy and `"snapcompact-memory"` archive reader.

- `"snapcompact"`
  ([`extension.gleam`](src/albedo_ext_snapcompact/extension.gleam), off by
  default): `requires: ["snapcompact-memory"]`,
  `tables: ["snapcompact_frames", "snapcompact_archive"]`, `uses: []`. Adds
  `SettingsPlugin` (`triggerPercent` default 80, `tailPercent` 10,
  `archivePercent` 20 with `0 < tailPercent < triggerPercent < 100`,
  `0 < archivePercent < 100`, optional `maxFrames` capped at 80) and
  `CompactionPlugin` (plus `FeaturePlugin` referencing `rolling`'s storage owner
  for text fallback).
- `"snapcompact-memory"` (`memory` in `extension.gleam`, on by default):
  `requires: []`, `tables: ["snapcompact_frames", "snapcompact_archive"]`,
  `uses: []`. Registers schema initialization, `TransferPlugin`, `CleanPlugin`
  (`extension_sql.delete_session`), `FollowPlugin` (clears session archive on
  `follow.Truncated` in the rewind transaction), `ToolPlugin` (`transcript.grep`
  and `transcript.read`), `FoldPlugin` (exposes saved archive text to other
  strategies), and `FeaturePlugin(rolling.owner())`.

## Frames and archive normalization

Snapcompact reads only the request's `ImageLimits` (`VisionProfile`), never
provider or model names, falling back to `rolling` when images are disabled. It
expands tabs to 4 spaces, collapses CR/LF runs, strips ANSI CSI/OSC sequences
safely over Unicode scalars (invalid bytes become replacement characters), and
renders batches with `sdk/renderer` (`albedo-render`, 30 s timeout) via
[`albedo_ports`](../../packages/albedo_ports/src/albedo_ports.gleam). Session
transfer carries saved archive text so the destination re-renders frames on
demand.

See [compaction](../../robot-docs/compaction.md).
