# Commands (`albedo_ext_commands`)

`"commands"` ([`extension.gleam`](src/albedo_ext_commands/extension.gleam), on
by default) declares built-in session slash commands and model-callable commands
shared by CLI, web clients, and the Python kernel.

- **Requires**: `[]`
- **Uses**: `capability.Selection`
- **Tables**: `[]`
- **Plugins**: `CommandPlugin`, `ClientPlugin`, `ToolPlugin` (`commands`)

`CommandPlugin` declares `/model`, `/reload`, `/context`, `/compact`, `/shake`,
`/compact-at`, `/raise-cap`, `/effort`, `/fast`, `/rename`, `/retitle` (user
only), and `/accounts`. [`client.gleam`](src/albedo_ext_commands/client.gleam)
maps client commands to typed HTTP operations rather than arbitrary
command-execution routes:

- `putCompaction` binds a client-owned `action_id` so clients can recover
  uncertain 202 admissions and await domain completion.
- `/shake` binds `getSessionMedia` (no arguments) and `shakeSessionMedia` (with
  arguments), and models call `commands.shake`.
- `/reload personas` reloads conventional persona files through the
  [`personas`](../personas/README.md) service.

[`commands.py`](../../python/bindings/session/albedo_plugins/commands.py)
exposes `commands.catalog()` and `commands.invoke(name, arguments)` alongside
generated async methods for model-callable commands.

See [commands](../../robot-docs/commands.md).
