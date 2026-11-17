# albedo_ext_skills

`albedo_ext_skills` discovers Agent Skills and prepares a session snapshot for
instructions, commands, and resource reads.

- [`extension`](src/albedo_ext_skills.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_skills/extension.gleam) prepares the SDK
  skill catalog and contributes one slash command per selected skill.
- The [Python binding](../../python/albedo_plugins/skills.py) exposes
  `skills.resources` and `skills.read`.
  [`service`](src/albedo_ext_skills/service.gleam) exposes load records and
  sidebar data.
- Cleanup and transfer contributions own recorded skill loads. `extension_at` in
  the implementation accepts an explicit home.

See [the skills reference](../../robot-docs/skills.md).
