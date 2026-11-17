# TUI fixture capture

`tuifixture` captures an existing session's transcript as JSON for
terminal-client benchmarks.

- [`main.go`](main.go) defines
  `go -C cli run ./cmd/tuifixture -session <id> -out /tmp/fixture.json` from the
  repository root.
- The command reads the session snapshot and history pages through the daemon
  client. It does not submit prompts or change the session.
- The output contains capture time, session metadata, the tail, and the newest
  4,000 transcript events by default. Pass `-full=0` to capture the entire
  transcript.

See [the tui reference](../../../robot-docs/tui.md).
