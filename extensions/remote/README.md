# Remote SSH kernel (`albedo_ext_remote`)

`"remote"` ([`extension.gleam`](src/albedo_ext_remote/extension.gleam), on by
default) lets Python sessions run tools and supervised jobs on remote SSH hosts
over persistent connections.

- **Requires**: `run`, which owns shared job notifications and their state
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ToolPlugin` (`remote` Python module), `SettingsPlugin` (`remote`
  fields `host`, `remoteCwd`, and `python`)

[`remote.py`](../../python/bindings/execution/albedo_plugins/remote.py) exposes
`remote.connect`, `remote.configure`, `remote.connections`, and
`remote.close_all`. Targets resolve in order from `remote.configure()`,
`$ALBEDO_SSH`, and `"remote"` in `extensions.json`. The daemon supplies the
configured defaults through `remote.settings`, including fallback values from
the legacy `ssh` section.

[`remote_ref.py`](../../python/bindings/execution/albedo_plugins/remote_ref.py)
owns call references and their mirrored results.
[`remote_commands.py`](../../python/bindings/execution/albedo_plugins/remote_commands.py)
tracks SSH command-mode jobs through launch, completion, and retention.

- Every remote call crosses the network and must be awaited (even calls that are
  synchronous locally).
- Remote hosts need Python 3.15+ (or degrade to SSH command mode with `rem.run`
  and `rem.shell`), and jobs spill output on the remote host except in degraded
  command mode. If the local SSH client fails to launch, awaiting the job raises
  the launch error. The job leaves the live list and its captured output records
  the failure. After launch, losing the client can leave the remote command
  running.
- Dropped connections require a fresh `remote.connect`. Failures raise
  `RemoteError`.

See [the detached kernel](../../robot-docs/kernel.md).
