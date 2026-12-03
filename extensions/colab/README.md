# albedo_ext_colab

`albedo_ext_colab` provisions and connects to Google Colab GPU and TPU runtimes
through the `remote` extension. Off by default, requires `["remote"]`, declares
no capabilities or tables.

- [`extension`](src/albedo_ext_colab.gleam) exports `extension()`.
- [`extension.gleam`](src/albedo_ext_colab/extension.gleam) contributes Google
  OAuth login and the `colab.account` host route.
- [`accounts.gleam`](src/albedo_ext_colab/accounts.gleam) returns the active
  account's email and access token to the kernel.

## Python binding and validation

[`colab.py`](../../python/albedo_plugins/colab.py) provides `instances`,
`status`, `launch` (`gpu="T4"`, `tpu=None`, `mem="standard"`), `stop`,
`connect`, and Jupyter HTTP helpers (`runtime_status`, `contents`, `read`,
`pull`).

- Assignment payloads validate lazily on first parse using private Pydantic v2
  models so unused kernels avoid Pydantic import cost.
- `endpoint` takes precedence over `id`, and `machineShape` takes precedence
  over `shape`. Integer enums normalize to strings (`variant`: `0=CPU`, `1=GPU`,
  `2=TPU`, and `shape`: `0=standard`, `1=highmem`), defaulting to `GPU`,
  `standard`, and `active`. Unknown fields remain in `ColabInstance.raw`.
- Malformed payloads raise `ColabError` naming the field path without leaking
  submitted values or proxy tokens. Do not log raw payloads in error handlers.

## Connections, HTTP access, and routing

- `connect` registers an SSH alias that disables host-key checking and connects
  through `remote.connect` over Colab's websocket proxy using an SSH public key
  from `~/.ssh` or `ssh_key=`.
- An occupied runtime SSH session raises `ColabSshSessionError`.
- `stop` unassigns the runtime and removes its alias, discarding runtime state.
  Recover needed files via Jupyter HTTP (`pull`, relative to Jupyter's root,
  supporting `resume=True` only for immutable files) before stopping.
- The `colab` [outbound route](../../robot-docs/network.md) applies to control,
  HTTP file access, and the SSH websocket bridge. Because the bridge runs in the
  kernel's environment, a remote kernel must be able to reach the proxy.

## Related pages

- [Remote extension](../remote/README.md)
- [Model authentication](../../robot-docs/auth.md)
- [The detached kernel](../../robot-docs/kernel.md)
- [All robot docs](../../robot-docs/README.md)
