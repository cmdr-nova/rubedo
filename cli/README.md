# Albedo CLI

The Go client provides the terminal client, command-line workflows, ACP adapter,
and local web server for the daemon.

- [`cmd/albedo`](cmd/albedo/main.go) builds the `albedo` executable.
  [`internal/cli`](internal/cli) parses commands and dispatches application
  workflows.
- [`internal/tui`](internal/tui/app.go) owns the interactive terminal
  application. [`internal/daemon`](internal/daemon) adapts the daemon HTTP and
  event protocols.
- [`internal/acp`](internal/acp/server.go) runs the line-delimited JSON-RPC
  editor adapter through `albedo acp`.
- [`internal/webui`](internal/webui/server.go) serves the browser client through
  `albedo web` and forwards authenticated API requests.
- [`tools/apigen`](tools/apigen/README.md) generates wire code.
  [`cmd/tuifixture`](cmd/tuifixture/README.md) captures transcript fixtures for
  TUI benchmarks.

See [the tui reference](../robot-docs/tui.md).
