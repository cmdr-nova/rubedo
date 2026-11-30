# Personas

The `personas` extension owns the catalog, immutable definitions, explicit file
import, and human-facing service. It has no actor or background file watcher.
The database is authoritative after import; editing a source file changes
nothing until an explicit import or `/reload personas`. Catalog edits do not
write files. A persona is a named source of [prompt values](prompts.md), not a
special kind of agent. Loading captures resolved instructions and optional
compaction guidance. Agent creation accepts that value without looking up the
catalog. Sessions own self-contained snapshots, so catalog edits, archive, and
cross-daemon transfer cannot change their instructions. The persona transfer
adapter explicitly excludes catalog heads and catalog revisions: a move carries
the selected session snapshot, not the source catalog, so destination catalog
identities cannot overwrite or collide with the pinned instructions.

## Files

A conventional project file is `.albedo/personas/<slug>.md`; a conventional
personal file is `$ALBEDO_HOME/personas/<slug>.md` (normally
`~/.albedo/personas/<slug>.md`). Private daemons use their own home, not the
process user’s other persona directory. Import accepts any explicitly supplied
absolute `.md` path; source directories are conventions, not a shell sandbox.
The filename supplies the ID: lowercase ASCII letters, digits, `_` and `-`, 1–64
characters, starting with a letter or digit. There is no `id` field.

Optional YAML frontmatter supports `name` (default slug), `description` (default
empty), `model` (`provider/model`), `effort`, ordered `includes`, and optional
`compaction`. Unknown or duplicate fields, unrecognized YAML tags, anchors and
aliases are rejected. Includes are relative `.md` paths resolved lexically from
the source filename, including sibling paths such as
`../persona-blocks/coding.md`. They contain plain Markdown, not nested persona
frontmatter. Includes are joined in order, then the body, with two newlines
between parts. Instructions must not be empty.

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
[persona compaction instructions](compaction.md#persona-compaction-instructions)
for mode behavior, pinning, and standalone-request costs.

Imports accept regular UTF-8 files (including symlinks to regular files), at
most 1 MiB each, matching the flattened export and composed instruction limits;
frontmatter is at most 208 KiB to allow escaped compaction instructions; there
are at most 32 includes; composed instructions are at most 1 MiB. Name and
description are at most 128 and 1024 UTF-8 bytes, model 256, effort 64; metadata
cannot contain controls. Compaction instructions are at most 32768 UTF-8 bytes
and cannot be whitespace-only. Their authored text is not composed with the
persona body or includes. Workspace and source path are at most 4096 bytes.
Import checks the complete JSON encoding of both detail and flattened export
before writing, with a small revision growth reserve below the HTTP response
budget. Failed imports write nothing.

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
serialize the precondition check and `save` in one `storage.query` callback.
`save` wraps immutable version insertion and head update in one database
transaction. Catalog reads use `storage.snapshot`. File import also records its
saved revision and source in `persona_file_baselines` in the same transaction.
Editor writes do not advance that baseline. Startup seeds baselines for
pre-editor definitions that lack the `includes` field. Reads of these old
definitions use `body=instructions` and `includes=[]` without changing the
stored immutable revision.

Discovery reads separately stored bounded metadata, never full instruction
snapshots. The unpaginated v1 catalog reports an explicit validation error above
200 visible items or the encoded response budget; it never silently truncates
the result.

Pinned prompt reads and transaction-local writes live in
[`storage/session_prompts`](../apps/albedo/src/albedo/storage/session_prompts.gleam).
Session creation, forks, and runtime preparation use that core owner rather than
importing extension internals. The
[`SDK metadata reader`](../packages/albedo_sdk/src/albedo_sdk/session_prompts.gleam)
checks session capabilities and reads through the injected core table
operations. Low-level runtime kernels can prepare before a conversation row
exists. They have no selected persona and use legacy instructions; storage and
invalid-snapshot errors still fail preparation.

## Explicit reload

[`reload.run`](../extensions/personas/src/albedo_ext_personas/reload.gleam) owns
the explicit reload. It scans `$ALBEDO_HOME/personas` and the requested
workspace’s `.albedo/personas` directory. An empty workspace scans personal
files only. Nonempty workspaces must be absolute local paths. Remote workspace
strings are rejected rather than interpreted as daemon-local directories.

Reload re-resolves ordered includes, so an include-only change creates a new
revision. Missing source directories are empty. Other directory errors and
invalid source files appear in `errors` without replacing last good definitions.
A deleted source does not archive its catalog head. Archived heads stay
archived. There is no watcher or silent session change. Error messages are
limited to 256 Unicode scalars plus an ellipsis when truncated. Reports keep the
full source path in a separate field.

Reload compares each head observed before file resolution with the head on the
writer. It also checks that the current revision and source match the last file
import baseline. A catalog edit or competing write produces a conflict instead
of an overwrite. Resolve a conflict with an explicit `POST /import` and the
current detail `ETag`. This records a new baseline, including when the imported
content already matches the catalog.

Reload examines at most 200 source files across both directories. It rejects an
oversized scan or worst-case report before importing anything. File parsing and
response validation run outside writer callbacks. Valid files commit separately,
so a later storage failure does not undo earlier imports. Retry explicitly after
checking the catalog. Unchanged imports reuse their revision.

## Human service

All routes are under `/extensions/personas`, authenticated by the daemon token.
Ordinary model Python bindings expose read-only `personas.list` and
`personas.load`, not persona mutation. Loading returns a `PromptSet` that can be
composed or passed directly to `agents.self.spawn` and `agents.start`. Those
operations do not interpret persona IDs or apply preset model/effort defaults.
This is a UI/tool boundary, not protection against a model with shell or file
access to the host database.

| Method and suffix                        | Contract                                                                                                         |
| ---------------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| `GET /items?workspace=...`               | `{items:[Metadata]}`                                                                                             |
| `GET /items/<slug>?workspace=...`        | Definition and `ETag`; workspace selection may fall back to global                                               |
| `POST /import`                           | `{workspace,path}`; `200` Definition and `ETag`                                                                  |
| `PUT /items/<slug>`                      | `{workspace,name,description,model,effort,body,includes,compaction?}`; Definition and `ETag`                     |
| `POST /reload`                           | `{workspace}`; `{imported:[Metadata],unchanged:[ID],conflicts:[{id,workspace,message}],errors:[{path,message}]}` |
| `POST /items/<slug>/preview`             | Same author payload as PUT; `{instructions}` without catalog or file writes                                      |
| `DELETE /items/<slug>?workspace=...`     | Archive exact scope with `If-Match`; `204`                                                                       |
| `GET /items/<slug>/export?workspace=...` | `{filename,content}`                                                                                             |

Import and editor PUT require exactly one precondition: `If-None-Match: *` for a
new or archived head, or `If-Match: <detail ETag>` for replacing the observed
head. Missing headers return 428, stale/conflicting preconditions 412, invalid
input 400, absent resources 404, storage failures 503. Import validates every
file before persisting the new version. PUT preserves the existing source or
derives an absolute conventional source for a new head, then resolves includes
relative to that source without creating a file. It checks the observed head and
request precondition again on the writer. No writes occur on validation or
precondition failure. PUT body text is at most 1 MiB and uses the same metadata,
include, composition, and encoded-response limits as file import. Model, effort,
and compaction are optional nullable values. Missing or null compaction uses
built-in behavior. A policy is `{mode,instructions}`, where `mode` is `augment`
or `replace_system`; unknown fields or modes fail validation. The service
accepts request bodies up to 1,200,000 bytes.

Preview shares PUT validation, source-base selection, and include composition.
It returns only resolved instructions and never saves a revision or file-import
baseline. Previewing a new ID does not create a catalog entry or source file. An
optional `If-Match` checks the observed head before and after file reads.

Metadata contains `id`, `revision`, `name`, `description`, `workspace`, nullable
`model` and `effort`, and `source`. Definition adds resolved `instructions`,
editable `body`, ordered `includes`, optional nullable `compaction`, and
`archived`. Compaction is pinned in the immutable session persona snapshot;
catalog updates do not change an existing selection. Missing compaction in older
stored definitions decodes as none. Canonical definitions omit `body` when it
equals `instructions`. Decode an absent body as `instructions`, not as an empty
string. An explicitly empty body is valid when includes supply instructions.
Export remains flattened. Unchanged reload IDs are unqualified and can appear
twice when both scopes have the same ID. Conflict entries carry their exact
workspace scope. Session summary and configuration carry bounded prompt-source
metadata and a separate `assistant_name`, not catalog definitions or full prompt
text.

## Terminal editing

The [terminal persona catalog](tui.md#persona-catalog-editing) edits existing
entries through the same conditional PUT as the web editor. It sends the
selected entry's actual scope, including when a workspace listing falls back to
a global definition. Its Markdown editor buffer preserves authored body and
ordered includes. It is not the flattened export format and is not a source file
import. Saves do not advance file-import baselines.

## Related pages

- [All topics](README.md)
- [Agents](agent-sessions.md)
- [Session settings](settings.md)
- [Context](context.md#selected-prompts)
- [Prompt values](prompts.md)
- [HTTP persona behavior](../docs/http-extensions.md#personas)
