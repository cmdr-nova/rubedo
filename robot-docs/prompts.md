# Prompt values

A prompt value carries resolved instructions rather than a catalog reference or
lazy file path.
[`prompts.gleam`](../packages/albedo_sdk/src/albedo_sdk/prompts.gleam) owns the
type, validation, wire encoding, and bounded metadata.

## Contents and limits

`PromptSet` contains optional `system` text, optional `compaction` guidance, and
ordered `sources`, requiring at least one instruction field. `system` cannot be
whitespace-only and is capped at 1 MiB UTF-8. `compaction` uses the
[compaction policy](compaction.md#persona-compaction-instructions) (capped at
32,768 UTF-8 bytes), and the encoded JSON payload is capped at 1 MiB. Authored
text is not trimmed.

Each `PromptSource` carries `name` (at most 128 UTF-8 bytes) and `path` (at most
4,096 bytes), plus optional `workspace` (at most 4,096 bytes), `id` (at most 64
bytes), and a positive `revision`. Strings cannot contain control characters,
and each set holds at most 32 sources. Sources are descriptive provenance only.
Derived `Metadata` JSON is capped at 8,192 UTF-8 bytes, with legacy
single-persona exceptions allowing up to 18 KiB. Model, effort, task, and
`assistant_name` belong to session configuration rather than `PromptSet`.

## Loading and composition

[`prompts.py`](../python/bindings/session/albedo_plugins/prompts.py) exposes
immutable `PromptSet`, `PromptSource`, and `CompactionPolicy` types plus
`prompts.compose`. `prompts.compose` joins instructions with two newlines,
clears catalog ID and revision provenance, and rejects multiple compaction
policies.

`await personas.load("reviewer")`
([`personas.py`](../python/bindings/session/albedo_plugins/personas.py))
resolves a visible [persona catalog](../extensions/personas/README.md) entry
into a `PromptSet` without applying preset model or effort defaults.
`await prompts.load_files(paths)` reads 1 to 32 explicit absolute regular UTF-8
files (including symlinks, any regular file on the daemon host) via
[`prompt_files.gleam`](../packages/albedo_sdk/src/albedo_sdk/prompt_files.gleam)
without reading frontmatter, templates, or remote filesystems.

## Metadata

`Metadata` reports `has_system`, `has_compaction`, and bounded source fields so
session and agent listings never load instruction bodies or catalog heads.

## Related pages

- [All topics](README.md)
- [Personas](../extensions/personas/README.md)
- [Agents](agent-sessions.md)
- [Request composition](context.md)
- [Compaction](compaction.md)
