# Personas

The `personas` extension owns the catalog, immutable definitions, explicit file
import, and human-facing service. It has no actor or background file watcher.
The database is authoritative after import; editing a source file changes
nothing until another import. A selected session stores a self-contained
immutable snapshot, so catalog edits, archive, and cross-daemon transfer cannot
change its instructions. The session subsystem owns that snapshot and creation
precedence. The persona transfer adapter explicitly excludes catalog heads and
catalog revisions: a move carries the selected session snapshot, not the source
catalog, so destination catalog identities cannot overwrite or collide with the
pinned instructions.

## Files

A conventional project file is `.albedo/personas/<slug>.md`; a conventional
global file is `~/.albedo/personas/<slug>.md`. Import accepts any explicitly
supplied absolute `.md` path; source directories are conventions, not a shell
sandbox. The filename supplies the ID: lowercase ASCII letters, digits, `_` and
`-`, 1–64 characters, starting with a letter or digit. There is no `id` field.

Optional YAML frontmatter supports `name` (default slug), `description` (default
empty), `model` (`provider/model`), `effort`, and ordered `includes`. Unknown or
duplicate fields, unrecognized YAML tags, anchors and aliases are rejected.
Includes are relative `.md` paths resolved from the importing file, including
sibling paths such as `../persona-blocks/coding.md`. They contain plain
Markdown, not nested persona frontmatter. Includes are joined in order, then the
body, with two newlines between parts. Instructions must not be empty.

```markdown
---
name: Rune
model: codex/gpt-6.1-sol
includes:
  - ../persona-blocks/coding.md
---
Keep the solution small and legible.
```

Imports accept regular UTF-8 files (including symlinks to regular files), at
most 256 KiB each; frontmatter is at most 16 KiB; there are at most 32 includes;
composed instructions are at most 1 MiB. Name and description are at most 128
and 1024 UTF-8 bytes, model 256, effort 64; metadata cannot contain controls.
Workspace and source path are at most 4096 bytes. Import checks the complete
JSON encoding of both detail and flattened export before writing, with a small
revision growth reserve below the HTTP response budget. Failed imports write
nothing.

## Catalog and revisions

Scope is the exact supplied workspace string; `""` is global. Discovery and
selection prefer an active exact-workspace match over an active global match.
Archive hides an exact scope's catalog head; immutable versions remain. An
archived project entry no longer shadows a global entry. Reimporting an archived
ID creates a new monotonically increasing revision; it does not resurrect or
modify an old revision. Unchanged active imports reuse their existing revision.
Export is canonical flattened Markdown with safely quoted frontmatter and no
`includes`.

[`sdk/personas`](../packages/albedo_sdk/src/albedo_sdk/personas.gleam) owns
shared value types, codecs, and the typed catalog reader contract. The
[personas ledger](../extensions/personas/src/albedo_ext_personas/ledger.gleam)
owns catalog queries and schema inside the personas extension. Composition
provides its reader through the existing extension and host contexts. Writers
serialize the precondition check and `save` in one `store.query` callback;
`save` wraps immutable version insertion and head update in one database
transaction. Catalog reads use `store.snapshot`. Discovery reads separately
stored bounded metadata, never full instruction snapshots. The unpaginated v1
catalog reports an explicit validation error above 200 visible items or the
encoded response budget; it never silently truncates the result.

Pinned snapshot reads and transaction-local writes live in
[`core session persona`](../apps/albedo/src/albedo/session/session_persona.gleam).
Session creation, forks, and runtime preparation use that core owner rather than
importing extension internals. The
[SDK metadata reader](../packages/albedo_sdk/src/albedo_sdk/session_persona.gleam)
checks session capabilities before using the injected core table operation.

## Human service

All routes are under `/extensions/personas`, authenticated by the daemon token.
Ordinary model Python bindings expose discovery and creation selection, not
persona mutation. This is a UI/tool boundary, not protection against a model
with shell or file access to the host database.

| Method and suffix                        | Contract                                                           |
| ---------------------------------------- | ------------------------------------------------------------------ |
| `GET /items?workspace=...`               | `{items:[Metadata]}`                                               |
| `GET /items/<slug>?workspace=...`        | Definition and `ETag`; workspace selection may fall back to global |
| `POST /import`                           | `{workspace,path}`; `200` Definition and `ETag`                    |
| `DELETE /items/<slug>?workspace=...`     | Archive exact scope with `If-Match`; `204`                         |
| `GET /items/<slug>/export?workspace=...` | `{filename,content}`                                               |

Import requires exactly one precondition: `If-None-Match: *` for a new or
archived head, or `If-Match: <detail ETag>` for replacing the observed head.
Missing headers return 428, stale/conflicting preconditions 412, invalid input
400, absent resources 404, storage failures 503. Import validates every file
before checking/persisting the new version; no writes occur on either validation
or precondition failure.

Metadata contains `id`, `revision`, `name`, `description`, `workspace`, nullable
`model` and `effort`, and `source`. Definition adds `instructions` and
`archived`. Session summary and configuration carry only metadata or null.

## Related pages

- [All topics](README.md)
- [Agents](agent-sessions.md)
- [Session settings](settings.md)
- [Context](context.md#selected-personas)
- [HTTP persona behavior](../docs/http-extensions.md#personas)
