# Albedo CLI

The Go client provides the terminal client, command-line workflows, ACP adapter,
and local web server for the daemon.

## Build and install

From `cli/`, build or install all five executables together with
`go build -o bin/ ./cmd/albedo...` or `go install ./cmd/albedo...`. Keep them in
the same directory, because the `albedo` dispatcher looks beside its own
executable when launching the others.

When changing dependencies in `cli/go.mod` or `cli/go.sum`, regenerate
[`cli/gomod2nix.toml`](gomod2nix.toml) inside `nix develop` with
`gomod2nix generate --dir cli`.

A missing executable exits with code 127, and an executable that cannot start
exits with code 126. Help text uses the command name you invoked, such as
`albedo web` or `albedo-web`.

## Executables

These executables handle CLI dispatch and client modes:

- `albedo` ([`cmd/albedo`](cmd/albedo/main.go)) dispatches commands through
  [`internal/cli`](internal/cli).
- `albedo-tui` owns interactive `open`, `new`, `resume`, and `login` views.
- `albedo-web` serves the browser client.
- `albedo-acp` serves editor stdio.
- `albedo-server` replaces itself with the selected foreground Gleam runtime,
  while `albedo daemon` manages the daemon lifecycle.

## Packages and tools

These Go packages and helper tools implement the client workflows:

- [`internal/cli`](internal/cli) parses commands and dispatches application
  workflows.
- [`internal/tui`](internal/tui/app.go) runs the interactive terminal
  application.
- [`internal/daemon`](internal/daemon) adapts the daemon HTTP and event
  protocols.
- [`internal/acp`](internal/acp/server.go) runs the line-delimited JSON-RPC
  editor adapter through `albedo acp`.
- [`internal/webui`](internal/webui/server.go) serves the browser client through
  `albedo web` and forwards authenticated API requests.
- [`tools/apigen`](tools/apigen/README.md) generates wire code.
- [`cmd/tuifixture`](cmd/tuifixture/README.md) captures transcript fixtures for
  TUI benchmarks.

See [the tui reference](../robot-docs/tui.md).
