# albedo_ports

`albedo_ports` starts local programs through Erlang ports and reads their output
in the process that owns the port. Its modules and helpers manage port input,
output, and lifetime:

- [`albedo_ports`](src/albedo_ports.gleam) exports `Setting`, `Event`, `open`,
  and `start` for process launch.
- `next`, `select`, `send`, `collect`, `close`, and `kill` handle port input,
  output, and lifetime.
- [`albedo_ports/subprocess`](src/albedo_ports/subprocess.gleam) provides
  bounded command execution and explicit environment construction.
- [`albedo_ports/unix_socket`](src/albedo_ports/unix_socket.gleam) connects to a
  unix stream socket and reads it as newline-delimited lines. The socket hands
  its owner one event per `ready`, so a fast peer waits in the kernel's buffer
  rather than in the owner's mailbox.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
