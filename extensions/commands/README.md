# albedo_ext_commands

`albedo_ext_commands` declares session commands shared by clients and the Python
kernel.

- [`extension`](src/albedo_ext_commands.gleam) returns the extension
  declaration.
- [`extension.gleam`](src/albedo_ext_commands/extension.gleam) contributes
  `/model`, `/reload`, `/context`, `/compact`, `/compact-at`, `/raise-cap`,
  `/effort`, `/fast`, `/rename`, `/retitle`, and `/accounts`.
- [`client`](src/albedo_ext_commands/client.gleam) maps client commands to typed
  HTTP operations. Resource commands identify those operations rather than
  arbitrary command-execution routes.
- The [Python binding](../../python/albedo_plugins/commands.py) exposes
  `commands.catalog` and `commands.invoke` for model-callable commands.

See [the commands reference](../../robot-docs/commands.md).
