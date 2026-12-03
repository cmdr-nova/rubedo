# Complete example programs

Start with the [worked tasks](../WORKED-EXAMPLES.md), not with copying the
entire directory into an application. These programs demonstrate the decisions
in the skill through concrete code and regression tests. They make no runtime
network calls and require no credentials. Search and log events are simulated
locally.

## Try one

From this directory, with a Go toolchain compatible with [go.mod](go.mod):

```sh
go mod tidy
go test -race ./...
go vet ./...
go run ./cmd/picker
```

Run `go run ./cmd/search` or `go run ./cmd/tail` separately for the other demos.
Resolve dependencies once. No `go.sum` file is fabricated here, because
transitive dependency checksums were unavailable in the authoring environment.

**Picker.** This demo is an inline selector. Up and Down move the cursor, and
`/` enters search mode. Pressing Escape or Enter from search returns to the list
while keeping the query. Pressing Enter in browse mode opens confirmation, and
pressing Enter again confirms and prints the captured ID to stdout. Pressing
Escape from confirmation returns to the list. `q` quits only in browse mode,
while Ctrl+C cancels anywhere. `--list` and `--id prod-eu` never open a
terminal. Interactive mode permits stdout redirection, requires terminal stdin
and stderr, and does not read candidate data from stdin.

**Search.** This demo is an inline text input with a 150 ms cancellable debounce
and an injected backend. Typing `slow` takes longer, `error` returns a
recoverable failure, and `queue` produces a match. Pressing Ctrl+R retries with
fresh request identity, and pressing Escape or Ctrl+C exits. The whole request
lifetime, including debounce, has a three-second timeout. Results clear on edit
rather than displaying as stale. A result list larger than the visible area
would need navigation and paging before adopting this demo for such a dataset.

**Tail.** This demo is a full-screen log monitor with a bounded 16-record
transport queue and a 32-record display ring. Up, Down, `j`, and `k` scroll the
view. End follows the latest entry, and `q` or Ctrl+C quits. A finite synthetic
stream allows testing closure, and the status reports retention eviction. It is
not a persistent logger or a multi-line transcript renderer.

## Where the behavior lives

| Concern                                        | File                                            |
| ---------------------------------------------- | ----------------------------------------------- |
| Focus, contextual help, confirmation           | [picker/model.go](cmd/picker/model.go)          |
| Identity and final-result semantics            | [picker/selection.go](cmd/picker/selection.go)  |
| TTY detection and stdout and stderr separation | [picker/main.go](cmd/picker/main.go)            |
| Request identity and cancellation              | [search/request.go](cmd/search/request.go)      |
| Tea commands and typed messages                | [search/model.go](cmd/search/model.go)          |
| Retention, reading anchor, following           | [tail/history.go](cmd/tail/history.go)          |
| Cancel-aware producer and receiver             | [tail/stream.go](cmd/tail/stream.go)            |
| One listener and no re-arm on closure          | [tail/model.go](cmd/tail/model.go)              |
| Actual cell clipping and v2 panels             | [display/render.go](internal/display/render.go) |
| Bounds and plain-text control policy           | [display/bounds.go](internal/display/bounds.go) |

## Check the examples

After resolving the versions in [go.mod](go.mod), run `go test -race ./...` and
`go vet ./...` from this directory. For focused checks without Charm
dependencies, compile the core files directly:

```sh
GO111MODULE=off go test cmd/picker/selection.go cmd/picker/selection_test.go
GO111MODULE=off go test cmd/search/request.go cmd/search/request_test.go
GO111MODULE=off go test cmd/tail/history.go cmd/tail/history_test.go cmd/tail/stream.go cmd/tail/stream_test.go
GO111MODULE=off go test internal/display/bounds.go internal/display/bounds_test.go
```

These commands omit the Charm models, rendering adapter, and CLI entry points.
They do not replace the full module checks or a real terminal review. Follow the
[testing and release guidance](../../references/testing-and-release.md) for
layout, Unicode, PTY, and interaction checks. Report commands and observations
from your own run rather than treating these instructions as evidence of a pass.
