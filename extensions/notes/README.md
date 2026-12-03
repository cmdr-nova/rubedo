# Notes (`albedo_ext_notes`)

`"notes"` ([`extension.gleam`](src/albedo_ext_notes/extension.gleam), on by
default) maintains model-authored session notes updated during compaction and
placed immediately after the active strategy's saved folds so cached prefixes
stay stable between compactions.

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `compaction_notes`
- **Plugins**: `TransferPlugin`, `SettingsPlugin`, `NotesPlugin`, `CleanPlugin`

## Behavior

Notes update when evicted history extends past the saved cut. Eviction is
measured against what the strategy kept, extended forward to a user message, and
treats empty keeps as full eviction. Summarizer failures retain the previous
notes and attach an observation error. Setting changes, storage reads, or saving
updated notes can still fail request preparation after the main strategy
commits. Session deletion clears saved notes, and
[`transfer.gleam`](src/albedo_ext_notes/transfer.gleam) carries notes on session
moves.

See [compaction](../../robot-docs/compaction.md).
