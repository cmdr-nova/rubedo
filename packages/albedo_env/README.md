# albedo_env

`albedo_env` reads and changes the VM environment and sends messages to the VM
logger. Its modules expose these helpers:

- [`albedo_env`](src/albedo_env.gleam) exposes `lookup` and `get`. `lookup`
  distinguishes an unset variable from an empty string, whereas `get` returns an
  empty string for either.
- `set` and `unset` change the environment shared by VM processes and later
  child programs.
- `os_pid` and `os_type` read the VM's OS process identifier and host operating
  system (`OsFamily`).
- [`albedo_env/log`](src/albedo_env/log.gleam) provides the logging functions.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
