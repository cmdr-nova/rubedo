# albedo_ext_notes

`albedo_ext_notes` writes model-authored notes during compaction and includes
them after the active strategy's saved folds.

- [`extension`](src/albedo_ext_notes.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_notes/extension.gleam) contributes a
  `NotesPlugin` with normal and forced preparation callbacks, plus settings.
- `initialise` creates the `compaction_notes` table. Cleanup removes a deleted
  session's notes.
- [`transfer`](src/albedo_ext_notes/transfer.gleam) carries notes during session
  moves. The durable transcript remains an input to note generation.

See [the compaction reference](../../robot-docs/compaction.md).
