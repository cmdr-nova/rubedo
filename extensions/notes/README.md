# Notes (`albedo_ext_notes`)

`"notes"` ([`extension.gleam`](src/albedo_ext_notes/extension.gleam), on by
default) maintains model-authored session notes updated during compaction and
placed immediately after the active strategy's saved folds so cached prefixes
stay stable between compactions.

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `compaction_notes`
- **Plugins**: `TransferPlugin`, `SettingsPlugin`, `NotesPlugin`, `CleanPlugin`,
  `FollowPlugin`, `MigrationPlugin` (`notes_prefix_digest`, additive)

## Behavior

Notes update when evicted history extends past the saved cut. Eviction is
measured against what the strategy kept, extended forward to a user message, and
treats empty keeps as full eviction. Summarizer failures retain the previous
notes and attach an observation error. Setting changes, storage reads, or saving
updated notes can still fail request preparation after the main strategy
commits. Saved notes apply while the canonical transcript still starts with the
rows they summarized. The stored row count fixes the end of that prefix even
when more output arrives in the same turn. At the next compaction, a grown turn
can be read again alongside the previous notes. The digest binds the stored
prefix, notes text, and legacy user-message cut. Provider projections and
tool-output image elision preserve matching notes. Older records without a
canonical digest are stale and will be rewritten on compaction. The follower
clears the session's notes on `follow.Truncated` in the rewind transaction, and
`CleanPlugin` clears them on session deletion, since `compaction_notes` has no
foreign key to `sessions`. Both run for a quarantined extension too and share
one delete that skips a `compaction_notes` that was never created, so neither a
rewind nor a deletion fails on it.
[`transfer.gleam`](src/albedo_ext_notes/transfer.gleam) carries notes on session
moves.

See [compaction](../../robot-docs/compaction.md).
