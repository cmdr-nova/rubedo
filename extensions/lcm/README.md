# albedo_ext_lcm

`albedo_ext_lcm` registers coding-lcm compaction and the lcm-memory retrieval
extension over a shared summary graph.

- [`extension`, `memory_extension`](src/albedo_ext_lcm.gleam) return the
  extension declarations.
- [`extension.gleam`](src/albedo_ext_lcm/extension.gleam) installs the
  `coding-lcm` strategy, settings, cleanup, and migration through the
  [albedo_lcm library](../../packages/albedo_lcm/README.md).
- [`memory`](src/albedo_ext_lcm/memory.gleam) installs `lcm-memory` with the
  `lcm.list`, `lcm.grep`, `lcm.describe`, and `lcm.expand` Python calls, fold
  reads, history follow, and transfer support.
- The shared graph belongs to `lcm-memory`. The host grants its storage owner to
  compaction strategies through their feature declarations.

See [the compaction reference](../../robot-docs/compaction.md).
