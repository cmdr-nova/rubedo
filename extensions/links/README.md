# albedo_ext_links

`albedo_ext_links` links workspaces into groups whose members can read shared
project memory and work items.

- [`extension`](src/albedo_ext_links.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_links/extension.gleam) contributes `/link`,
  a client operation, and managed context for the current group.
- [`service`](src/albedo_ext_links/service.gleam) exposes
  `/extensions/links/groups` and group changes through the SDK link operations.
- Link membership stays on the daemon that created the group. Each workspace
  keeps ownership of its own data.

See [the workspaces reference](../../robot-docs/workspaces.md).
