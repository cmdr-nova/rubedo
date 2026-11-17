# albedo_ext_instructions

`albedo_ext_instructions` adds project and user instruction files to prepared
session context.

- [`extension`](src/albedo_ext_instructions.gleam) returns the extension
  declaration.
- [`extension.gleam`](src/albedo_ext_instructions/extension.gleam) contributes a
  managed callback that asks the host's `Preparation.instructions` to discover
  and read the files.
- `extension_at` in that implementation accepts an explicit home for tests and
  embedders.
- The contribution contains context and warnings. The host owns file selection
  and capability preferences.

See [the skills reference](../../robot-docs/skills.md).
