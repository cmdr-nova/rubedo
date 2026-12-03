# albedo_lcm

`albedo_lcm` implements coding-lcm request projection and the summary graph
shared with `persistent-agent`. This package is an internal shared extension
library whose modules handle projection and graph state:

- [`albedo_lcm`](src/albedo_lcm.gleam) exposes `Config`, `validate`, `project`,
  and `compact` for source-backed summaries and a verbatim transcript tail.
- [`albedo_lcm/graph`](src/albedo_lcm/graph.gleam) exposes `Node`, graph reads,
  summary writes, and pending-memory publication.
- `graph.owner` names the `lcm-memory` storage owner, so callers use its granted
  handle for graph operations.
- The [lcm extension](../../extensions/lcm/README.md) installs the strategy and
  retrieval contributions.

See [the compaction reference](../../robot-docs/compaction.md).
