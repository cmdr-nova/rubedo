# Prompt values

A prompt value carries resolved instructions rather than a catalog reference or
lazy file path.
[`prompts.gleam`](../packages/albedo_sdk/src/albedo_sdk/prompts.gleam) owns the
type, validation, wire encoding, and bounded metadata.

## Contents and limits

`PromptSet` contains optional `system` text, optional `compaction` guidance, and
ordered `sources` (requiring at least one instruction field). `system` cannot be
whitespace-only and caps at 1 MiB UTF-8, `compaction` uses
[compaction policy](compaction.md#persona-compaction-instructions) (capped at
32,768 UTF-8 bytes), and the encoded JSON payload caps at 1 MiB. Authored text
is not trimmed.

Each `PromptSource` carries `name` (<= 128 UTF-8 bytes) and `path` (<= 4,096
bytes), plus optional `workspace` (<= 4,096 bytes), `id` (<= 64 bytes), and
positive `revision`, with no control characters and at most 32 sources per set.
Sources are descriptive provenance only. Derived `Metadata` JSON caps at 8,192
UTF-8 bytes (legacy single-persona exceptions allow up to 18 KiB). Model,
effort, task, and `assistant_name` belong to session configuration, not
`PromptSet`.

## Loading and composition

[`prompts.py`](../python/albedo_plugins/prompts.py) exposes immutable
`PromptSet`, `PromptSource`, and `CompactionPolicy` types plus `prompts.compose`
(joining instructions with two newlines, clearing catalog ID/revision
provenance, and rejecting multiple compaction policies).

`await personas.load("reviewer")`
([`personas.py`](../python/albedo_plugins/personas.py)) resolves a visible
[persona catalog](../extensions/personas/README.md) entry into a `PromptSet`
without applying preset model/effort defaults. `await prompts.load_files(paths)`
reads 1 to 32 explicit absolute regular UTF-8 files (including symlinks, any
regular file on the daemon host) via
[`prompt_files.gleam`](../packages/albedo_sdk/src/albedo_sdk/prompt_files.gleam)
without reading frontmatter, templates, or remote filesystems.

## Metadata

`Metadata` reports `has_system`, `has_compaction`, and bounded source fields so
session/agent listings never load instruction bodies or catalog heads.

## Related pages

- [All topics](README.md)
- [Personas](../extensions/personas/README.md)
- [Agents](agent-sessions.md)
- [Request composition](context.md)
- [Compaction](compaction.md)
