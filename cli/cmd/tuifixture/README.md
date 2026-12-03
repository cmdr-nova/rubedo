# TUI fixture capture

`tuifixture` captures an existing session's transcript as JSON for
terminal-client benchmarks. Its entrypoint lives in [`main.go`](main.go).

Run the capture command from the repository root:

```sh
go -C cli run ./cmd/tuifixture -session <id> -out /tmp/fixture.json
```

The command reads the session snapshot and history pages through the daemon
client without submitting prompts or changing the session. By default, the
output contains capture time, session metadata, the tail, and the newest 4,000
transcript events. Pass `-full=0` to capture the entire transcript.

See [the tui reference](../../../robot-docs/tui.md).
