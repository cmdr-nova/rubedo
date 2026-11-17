# albedo_ext_snapcompact

`albedo_ext_snapcompact` compacts older transcript text into rendered frames or
serialized text and exposes archive retrieval.

- [`extension`, `memory`](src/albedo_ext_snapcompact.gleam) return the extension
  declarations.
- [`extension.gleam`](src/albedo_ext_snapcompact/extension.gleam) registers the
  `snapcompact` strategy, settings, and cleanup. It uses the native renderer for
  image frames.
- `memory` registers `snapcompact-memory`, with `transcript.grep` and
  `transcript.read` routes, stored fold reads, and archive transfer.
- Both declarations use the rolling storage owner for shared projection state.

See [the compaction reference](../../robot-docs/compaction.md).
