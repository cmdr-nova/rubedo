# Personas (`albedo_ext_personas`)

`"personas"` ([`extension.gleam`](src/albedo_ext_personas/extension.gleam), on
by default) owns the persona catalog, immutable definitions, explicit file
import, and human service routes under `/extensions/personas`.

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `persona_definitions`, `persona_file_baselines`, `persona_heads`
- **Plugins**: `ServicePlugin`, `TransferPlugin`

There is no actor or background file watcher. The database becomes authoritative
after import, so editing a file changes nothing until an explicit import or
reload. A persona is a named source of
[prompt values](../../robot-docs/prompts.md) carrying resolved instructions,
optional model and effort defaults, and optional compaction guidance. Sessions
pin self-contained snapshots, and the transfer adapter moves the selected
session snapshot without source catalog heads or revisions.

## Files

Conventional paths are `.albedo/personas/<slug>.md` in a workspace and
`$ALBEDO_HOME/personas/<slug>.md` personally (`~/.albedo/personas/<slug>.md`).
Private daemons use their own home. Explicit import accepts any regular UTF-8
`.md` file (including symlinks to regular files) at an absolute path. The
filename sets the ID (`1-64` chars, `[a-z0-9_-]`, starting with `[a-z0-9]`).

Optional YAML frontmatter supports `name` (default slug), `description` (default
empty), `model` (`provider/model`), `effort`, ordered `includes`, and optional
`compaction` (`{mode, instructions}`). Unknown or duplicate fields, custom tags,
anchors, and aliases are rejected. `includes` are relative `.md` paths resolved
lexically from the source filename (up to 32 plain-Markdown files, no nested
frontmatter), joined with the body by two newlines. Composed instructions must
be nonempty.

```markdown
---
name: Rune
model: codex/gpt-6.1-sol
includes:
  - ../persona-blocks/coding.md
compaction:
  mode: augment
  instructions: |
    Summarize decisions and unresolved questions before implementation details.
---
Keep the solution small and legible.
```

See
[persona compaction instructions](../../robot-docs/compaction.md#persona-compaction-instructions)
for compaction behavior. All fields are checked against JSON response budgets
before writing, within these size limits:

- 1 MiB for source files, exports, and composed instructions
- 208 KiB for frontmatter
- 128 bytes for `name`
- 1,024 bytes for `description`
- 256 bytes for `model`
- 64 bytes for `effort`
- 32,768 bytes for nonempty `compaction.instructions`
- 4,096 bytes for workspace and source paths

## Catalog and revisions

Scope is the supplied workspace string (`""` is global). Lookup prefers an
active exact-workspace match over global. Archiving hides a scope head while
preserving immutable revisions, allowing global fallback again. Reimporting an
archived ID creates a new revision. Unchanged active imports reuse the current
revision. Export renders flattened Markdown without `includes`.

[`personas.gleam`](../../packages/albedo_sdk/src/albedo_sdk/personas.gleam) owns
shared types and codecs, while
[`ledger.gleam`](src/albedo_ext_personas/ledger.gleam) owns schema and queries.
Writers serialize preconditions and `save` in one transaction (`storage.query`),
and file imports record baselines in `persona_file_baselines` (seeded on startup
for pre-editor definitions without `includes`). Unpaginated `v1` catalog
listings fail explicitly above 200 visible items or the response budget rather
than truncating.

Pinned session snapshots live in core
[`storage/session_prompts.gleam`](../../apps/albedo/src/albedo/storage/session_prompts.gleam)
and the SDK reader
[`sdk/session_prompts.gleam`](../../packages/albedo_sdk/src/albedo_sdk/session_prompts.gleam).
Low-level kernels before a conversation row use legacy instructions, while
storage or snapshot errors fail preparation.

## Explicit reload

[`reload.gleam`](src/albedo_ext_personas/reload.gleam) scans
`$ALBEDO_HOME/personas` and local `<workspace>/.albedo/personas` (empty
workspace scans personal files only, and remote workspace strings are rejected).
It re-resolves `includes` so include-only edits create new revisions. Missing
directories are empty, invalid files report truncated errors (`<= 256` scalars)
without replacing prior good versions, and deleted files leave catalog heads
unchanged.

Reload checks heads and `persona_file_baselines`, reporting conflicts instead of
overwriting catalog edits. Resolve conflicts with `POST /import` and `If-Match`.
Scans examine at most 200 files total, parse before acquiring writer locks, and
commit valid files individually.

## Human service

All routes live under `/extensions/personas` with daemon-token auth. Agent
Python bindings expose only read-only `personas.list` and `personas.load`
(`PromptSet` values for `agents.self.spawn` and `agents.start`).

| Method and suffix                        | Contract                                                                                                                |
| ---------------------------------------- | ----------------------------------------------------------------------------------------------------------------------- |
| `GET /items?workspace=...`               | `{items:[Metadata]}`                                                                                                    |
| `GET /items/<slug>?workspace=...`        | Definition and `ETag` (falls back to global)                                                                            |
| `POST /import`                           | `{workspace,path}` returns Definition and `ETag`                                                                        |
| `PUT /items/<slug>`                      | `{workspace,name,description,model,effort,body,includes,compaction?}` returns Definition and `ETag`                     |
| `POST /reload`                           | `{workspace}` returns `{imported:[Metadata],unchanged:[ID],conflicts:[{id,workspace,message}],errors:[{path,message}]}` |
| `POST /items/<slug>/preview`             | Same body as `PUT`, returns `{instructions}` without writing                                                            |
| `DELETE /items/<slug>?workspace=...`     | Archive exact scope with `If-Match`, returns `204`                                                                      |
| `GET /items/<slug>/export?workspace=...` | `{filename,content}`                                                                                                    |

`POST /import` and `PUT /items/<slug>` require `If-None-Match: *` (for a new or
archived head) or `If-Match: <detail ETag>`. Errors return 428 (missing
precondition), 412 (stale precondition), 400 (validation), 404 (not found), or
503 (storage), with a 1,200,000-byte request cap on `PUT`.

`PUT` preserves or derives an absolute conventional source base to resolve
`includes` without writing files or advancing file-import baselines. Preview
shares validation without writing. Canonical definitions omit `body` when it
equals `instructions`. Compaction mode must be `augment` or `replace_system`.

## Terminal and CLI

- `/reload personas` and `albedo personas reload` (or `--global`) call
  `POST /reload` through the personas service.
- TUI `/persona` and `albedo personas select <session> <persona>` select or
  `--clear` a session persona, applying persona model and effort defaults only
  with `--apply-defaults`.
- [TUI persona editing](../../robot-docs/tui.md#persona-catalog-editing) edits
  the entry's exact scope with conditional `PUT`.

See also [agent sessions](../../robot-docs/agent-sessions.md),
[session settings](../../robot-docs/settings.md),
[context](../../robot-docs/context.md#selected-prompts), and
[HTTP extensions](../../docs/http-extensions.md#personas).
