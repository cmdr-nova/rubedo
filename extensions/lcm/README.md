# LCM (`albedo_ext_lcm`)

[The LCM package](src/albedo_ext_lcm.gleam) provides `"coding-lcm"` compaction
and `"lcm-memory"` summary retrieval over a shared hierarchical DAG built on
[`albedo_lcm`](../../packages/albedo_lcm/README.md).

- `"coding-lcm"` ([`extension.gleam`](src/albedo_ext_lcm/extension.gleam), off
  by default) requires `["lcm-memory"]`, creates no tables (`[]`), and declares
  no capabilities (`uses: []`). It adds `SettingsPlugin` over the shared
  compaction strategy (`CompactionPlugin` and a `FeaturePlugin` referencing
  `lcm-memory`'s owner).
- `"lcm-memory"` ([`memory.gleam`](src/albedo_ext_lcm/memory.gleam), on by
  default) has no extension dependencies (`requires: []`), owns no extension
  tables (`tables: []`, because graph tables belong to `albedo_lcm`), and
  declares no capabilities (`uses: []`). It registers `TransferPlugin`,
  `ToolPlugin` (`lcm.list`, `lcm.grep`, `lcm.describe`, `lcm.expand`),
  `FollowPlugin`, `CleanPlugin`, and schema initialization.

## Graph, retrieval, and lifecycle

`"lcm-memory"` owns the shared graph tables used by both `"coding-lcm"` and
[`persistent-agent`](../persistent_agent/README.md). Strategies access the graph
under `"lcm-memory"`'s storage handle through `FeaturePlugin`. `"lcm-memory"`
follows forks and rewinds regardless of active strategy, copying contained
frontier nodes on fork and restoring complete children when rewinding past a
node. Deleting a session removes its graph.

[`graph.gleam`](../../packages/albedo_lcm/src/albedo_lcm/graph.gleam) implements
`lcm.grep` in Gleam across summary pages to find the first frontier node
covering each matching source row.
[`uncovered_of`](../../packages/albedo_lcm/src/albedo_lcm.gleam) keeps a turn's
user message verbatim before the tail until the next fold so new turns append
cleanly and preserve provider prompt caches.

Only `compact` checks that the pinned system prompt, extension context, and tool
schemas fit the context window. `project` reads saved state and never refuses a
request on that ground, so a request over its trigger sizes the prompt alone
once, during the fold.

See [compaction](../../robot-docs/compaction.md).
