# ACP adapter

The CLI ACP adapter translates line-delimited JSON-RPC requests to daemon
operations. [`server.go`](../cli/internal/acp/server.go) owns the connection and
dispatch. The daemon owns accepted work. See [sessions](sessions.md) for the
underlying actor and stream.

## Connection and requests

`Run` creates a random connection token, reads JSON-RPC lines, and serializes
responses through a writer. It handles `initialize`, `session/list`,
`session/new`, `session/resume`, `session/load`, `session/close`,
`session/delete`, `session/set_config_option`, and `session/prompt`.
`session/cancel` is handled as a notification. Unknown request methods return
`method_not_found`. `authenticate` returns an error because the adapter offers
no authentication methods. See [`server.go`](../cli/internal/acp/server.go).

EOF disconnects the adapter but accepted work remains daemon-owned. The adapter
releases its attachments on exit. [`session.go`](../cli/internal/acp/session.go)
observes daemon events and renews each session lease.

The adapter pins ACP schema v1.32.0 in
[`testdata`](../cli/internal/acp/testdata/acp-schema-v1.32.0.json) and rejects
an `initialize` without a positive `protocolVersion`.

[`state.go`](../cli/internal/acp/state.go) owns the session lifecycle as pure
transitions over one activity slot, an explicit observation phase, and a window
value. A transition returns effects; `session.go` performs the backend and
writer IO. [`reconcile.go`](../cli/internal/acp/reconcile.go) owns the bounded
identity metadata that orders live output against durable replay. Add new prompt
states to the transition model, not as booleans on `session`.

## Ownership and recovery

[`acp_attachments.gleam`](../apps/albedo/src/albedo/acp/acp_attachments.gleam)
owns writer attachments and overlays in a daemon-lifetime actor. The normal
lease is 20 seconds and heartbeat interval is 5 seconds, before test time
scaling. Attachments and overlays are not durable across a daemon or attachment
actor restart.

The session actor checks the attachment token when authorizing ACP cancellation.
A missing or lost attachment returns `attachment_lost`. An enabled overlay that
must be restored returns `overlay_reattach_required`. A failed reload can return
`overlay_installed_reload_failed`. The attachment holder may also compact its
own session through the compaction route. A client without a token still gets
`acp_owned`; a wrong token gets `attachment_lost`. See
[`acp_session.gleam`](../apps/albedo/src/albedo/acp/acp_session.gleam).

## Models and history

The adapter backend exposes model listing and selection, per-model reasoning
effort, session context window, session listing, and paged history. Effort and
window choices come from the model catalogue and are written with the attachment
holder's token. Effort levels and window choices are refreshed from the
session-scoped catalog after attach and after each config write, so
account-specific levels are not missed; a refresh that omits the current model
keeps the one already selected. The compaction strategy option is
session-scoped: `auto` follows the installed default, and each other choice
selects a compaction extension for this session only. The effort option is
always reported, with `inherit` and `default` available even when the model
lists no reasoning levels, so the saved choice stays visible. The context-window
option offers `0` as "Automatic" when no override is saved; selecting it again
is a local no-op. A model switch keeps a saved window when the catalogue refresh
does not report one. [`models.go`](../cli/internal/acp/models.go) and
[`load.go`](../cli/internal/acp/load.go) translate those operations.
[`session.go`](../cli/internal/acp/session.go) reconciles observed output with
durable events and bounds its reconciliation metadata. A failed stream can make
observation uncertain.

## Usage, compaction, and commands

[`session.go`](../cli/internal/acp/session.go) translates daemon usage events
into ACP v1 `usage_update` notifications. ACP requires a non-null `size`, so the
adapter waits for the session window from `ChatClient.ContextWindow`. That value
is the configured session window or the active compaction strategy's limit, not
necessarily the model's catalogue limit. When no window is known, the adapter
sends no usage update. It re-reads the window when the model or the configured
window changes. `used` is the prompt tokens of the latest call, its total
tokens, or the daemon's estimated request size when the call has no measurement.
It is clamped to the window. Cost uses `USD`, or `credits` for a counted
statement.

A live `compacted` event becomes one `compaction_update` with status `completed`
and the retained summary as a text block. The client must have advertised
`clientCapabilities.session.compaction: {}` in `initialize`; a failed compaction
reports the same capability-gated entity with status `failed` and an error
string. The ID combines the daemon generation and stream sequence, so a new
session actor does not reuse a boundary ID. Replayed rows use their durable
transcript entry as the ID, so a loaded session shows past compaction boundaries
too.

Each attach advertises a `compact` command with `available_commands_update`. A
`/compact` prompt, optionally followed by other content blocks, calls the
daemon's compaction action; the command is not sent to the model. A command sent
while a turn runs waits for that turn, like a queued prompt; a second waiting
activity is refused. A daemon report with a failure is acknowledged with
`end_turn` and, when the client advertised compaction support, reported as a
`failed` `compaction_update`; an `unchanged` report is acknowledged with
`end_turn`. The command's 195 s deadline outlasts the daemon's action.
`session/cancel` answers a pending command with `cancelled` but does not stop
the daemon's compaction. See
[`validation.go`](../cli/internal/acp/validation.go) and
[`app/acp.go`](../cli/internal/app/acp.go).

## MCP overlays

The editor can supply MCP servers as a session overlay.
[`acp.validate`](../apps/albedo/src/albedo/acp/acp.gleam) requires absolute
command paths, unique server names, and unique environment variable names per
server. Overlay names cannot shadow globally configured server names.
[`http_acp.validate_and_probe_overlay`](../apps/albedo/src/albedo/http/http_acp.gleam)
reads those names from the installed `McpServersPlugin` and starts candidates
with the installed `EditorMcpPlugin`. Both answer while their extensions are
disabled. Without an `McpServersPlugin`, no names are reserved. Without an
`EditorMcpPlugin`, a non-empty overlay fails with `409 mcp_overlay_failed`. See
[plugins](plugins.md#mcp-settings-and-editor-probes). The daemon stores keyed
fingerprints of server configuration, while the live overlay is held by the
attachment actor.

[`acp_session.publish`](../apps/albedo/src/albedo/acp/acp_session.gleam)
publishes at an idle session boundary and restores the previous durable
requirement if publication fails. A session that requires an absent overlay must
reattach before using it. Overlay contents and credentials are runtime
configuration and must be handled accordingly.

Session preparation reaches the overlay through
[`acp_overlay.resolve`](../apps/albedo/src/albedo/acp/acp_overlay.gleam), which
the composition binds to `extension.Preparation.editor_overlay`. It reads the
ACP marker first and returns `None` for a session without one, so ordinary turns
do not load `acp_session`. Its catalogue lookup and save callbacks keep the
revision it captured. See [MCP](mcp.md#editor-servers-over-acp).

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Session attachment](sessions.md)
- [MCP extension](mcp.md)
