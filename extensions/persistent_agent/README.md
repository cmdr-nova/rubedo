# Persistent agent (`albedo_ext_persistent_agent`)

`"persistent-agent"`
([`extension.gleam`](src/albedo_ext_persistent_agent/extension.gleam), off by
default) forms dated, first-person memories in the background and folds and
consolidates older history over the
[shared LCM summary graph](../../packages/albedo_lcm/README.md) owned by
[`lcm-memory`](../lcm/README.md).

- **Requires**: `["lcm-memory"]`
- **Uses**: `[]`
- **Tables**: `persistent_agent_failed_merge`
- **Plugins**: `SettingsPlugin`, `CompactionPlugin`, `OwnedManagedPlugin`,
  `CleanPlugin`, `TransferPlugin`, `FeaturePlugin`

## Memory formation and consolidation

Settings (`persistent-agent`) default to `foldTokens = 400_000` (or 85% of a
smaller window), `tailTokens = 100_000`, `memoryTokens = 60_000`,
`chunkTokens = 25_000`, `reformDays = 3`, and optional `contextWindowTokens`.
`OwnedManagedPlugin` runs a background memory former once uncommitted history
passes `chunkTokens`. Folds start only once request sizes rely on trusted
measured usage or settled estimates (never provisional estimates).

When total memory exceeds `memoryTokens`,
[`consolidation.gleam`](src/albedo_ext_persistent_agent/consolidation.gleam)
plans batches oldest-first with up to four concurrent merges per compaction
pass:

- It merges groups of four at the same level, falling back to pairs.
- It keeps the newest trailing level-0 group intact unless that group spans the
  whole frontier with nothing merged yet.
- Merged parents stay in the LCM graph for `lcm.grep`, `lcm.describe`, and
  `lcm.expand`.

Merges that hit output limits (`cut_off`) or fail to reduce size by at least 10%
are discarded. If a pair merge also fails or is discarded,
[`failures.gleam`](src/albedo_ext_persistent_agent/failures.gleam) records a
24-hour (`86_400_000` ms) backoff in `persistent_agent_failed_merge`.

`CleanPlugin` removes session rows from `persistent_agent_failed_merge` (while
`"lcm-memory"` cleans the summary graph). Transfers move the LCM graph through
`"lcm-memory"` and leave failed-merge records behind.

See [compaction](../../robot-docs/compaction.md).
