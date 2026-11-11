# Customization details

## Write a skill file

The catalog exposes selected skills' names and descriptions. The body loads when
read or activated, so make the description identify concrete tasks.

```markdown
---
name: release-notes
description: Draft release notes from merged pull requests and tags. Use for changelogs or summaries of shipped changes.
---

# Release notes

Read the selected release's merged changes and tags before drafting.
```

- `name` has 1 to 64 ASCII lowercase letters, digits, and single separating
  hyphens, matching the directory. Write it explicitly. Albedo accepts a missing
  name by using the directory name.
- `description` is required and has at most 1024 characters.
- `license`, `compatibility`, and `metadata` are optional. `allowed-tools`
  grants neither tools nor permissions.

Put decisions, inputs, constraints, and completion criteria first. State
required tools or accounts early. Keep occasional detail in linked supporting
files: `references/` for longer guidance, `scripts/` for helpers, and `assets/`
for templates. Add only resources the workflow needs and say when to use them.
Loading a skill runs no scripts or imports and fetches no links. Execute helpers
only within the authorized task.

Invalid names, missing descriptions, or directory-name mismatches produce
catalog diagnostics. Valid files can also be disabled, shadowed, or unavailable.
Selected skills have slash commands. Reserved names use `/skill:<name>`.

## Override the system prompt

`SYSTEM.md` and `APPEND_SYSTEM.md` are case-insensitive special names, excluded
from ordinary instruction loading. Discovery order is:

1. Project root.
2. Project `.agents/`.
3. Project `.albedo/`.
4. User `.agents/`.
5. User `.albedo/`.

`APPEND_SYSTEM.md` uses every match in that order, after the base prompt and
extension context, ahead of ordinary instruction files.

`SYSTEM.md` uses only the highest-priority match and replaces the base prompt.
Extension context and instruction files still follow it. Prefer appending unless
the user wants to replace built-in guidance.

Reload can retain the cached prompt and communicate changed text as a note. The
revised prompt takes over after compaction or in a new session. Tool-set changes
can invalidate the cache instead. A retained cache does not imply a failed
reload.
