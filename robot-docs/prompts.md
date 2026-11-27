# Prompt values

A prompt value carries resolved instructions, not a catalog lookup or a file
reference to read later. The shared
[`prompts` module](../packages/albedo_sdk/src/albedo_sdk/prompts.gleam) owns the
value, validation, wire encoding, and bounded metadata.

## Contents and limits

`PromptSet` has optional `system` instructions, optional `compaction` guidance,
and ordered `sources`. At least one instruction purpose must be present. Main
instructions cannot be whitespace-only and take at most 1 MiB of UTF-8 text.
Compaction uses the existing [compaction policy](compaction.md), including its
32768-byte bound. Validation also checks the complete encoded value against the
1 MiB response budget, so escaped text and metadata can reach the budget before
plain text reaches its limit. Authored instruction text is not trimmed.

A source has a `name` and `path`, with optional `workspace`, `id`, and
`revision`. These describe where content came from. They do not grant
permissions or cause another lookup. A value has at most 32 sources. Names take
at most 128 UTF-8 bytes, paths and workspaces 4096, and IDs 64. Source metadata
cannot contain control bytes. A supplied revision must be positive. For new
prompt values, compact UTF-8 JSON for the derived `Metadata` is limited to 8192
bytes, separately from the full 1 MiB prompt-value budget. This keeps session
list metadata bounded even when source descriptions are long. Normal metadata
reads enforce the same 8192-byte limit. Stored legacy metadata may use a narrow
exception: exactly one nonblank named source with workspace, ID, and revision
present may be read up to 18 KiB of compact UTF-8 JSON, still subject to every
per-source limit. This covers the old single-persona projection and its saved
envelope; multiple over-limit sources are not exempt.

Literal text normalizes to main instructions with no compaction policy or
sources. Unknown prompt fields are rejected. Model, effort, task, and assistant
display identity are separate session configuration, not fields in this value.

## Loading and composition

The [Python binding](../python/albedo_plugins/prompts.py) exposes immutable
`PromptSet`, `PromptSource`, and `CompactionPolicy` records. `prompts.compose`
joins main instruction parts in order with two newlines. It rejects multiple
compaction policies rather than choosing one silently. Composed source details
remain descriptive, but no longer claim an unchanged catalog ID or revision.

`await personas.load("reviewer")` returns a `PromptSet`, not a persona selector.
The [persona binding](../python/albedo_plugins/personas.py) resolves the visible
catalog entry at load time. `await personas.list()` returns bounded library
metadata. Model and effort defaults in that metadata are not applied by loading
or passing the resulting value to an agent.

`await prompts.load_files(paths)` reads 1 to 32 explicit absolute UTF-8 Markdown
paths on the daemon's filesystem. It does not read a remote kernel's files or
interpret remote-location strings. It does not import files, resolve catalog
entries, interpret frontmatter, or expand templates. The
[file loader](../packages/albedo_sdk/src/albedo_sdk/prompt_files.gleam) checks
regular-file status, reads at most the remaining text budget plus one byte, and
rejects overflow before decoding text. Ordered texts are joined with two
newlines. Symlinks to regular files are allowed. The value keeps the bytes read,
not a live link to the files.

## Metadata

`Metadata` reports `has_system`, `has_compaction`, and bounded source details.
Agent and session lists must use it rather than return full instruction bodies.
A metadata read does not load source files or consult a catalog head.

## Related pages

- [All topics](README.md)
- [Persona library](personas.md)
- [Agents](agent-sessions.md)
- [Request composition](context.md)
- [Compaction](compaction.md)
