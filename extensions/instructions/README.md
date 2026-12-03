# Instructions (`albedo_ext_instructions`)

`"instructions"`
([`extension.gleam`](src/albedo_ext_instructions/extension.gleam), on by
default) adds discovered `AGENTS.md`, `CLAUDE.md`, and Markdown instruction
files from project and user directories, followed by Albedo's built-in
instructions, into session context. The package exposes `extension()` and
`extension_at(home: String)` for tests and embedders.

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ManagedPlugin`

Session preparation calls `Preparation.instructions` so the host owns directory
selection, remote project mirror handling, and capability preferences, and
returns combined context and diagnostics.

See [skills](../skills/README.md) and
[extensions](../../robot-docs/extensions.md).
