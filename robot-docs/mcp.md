# MCP extension

The MCP extensions provide session-owned connections and expose discovered
operations through Python. Configured servers and editor-provided servers have
separate host routes but share the `mcp` binding. See
[MCP extension](../extensions/mcp/src/albedo_ext_mcp/extension.gleam) and
[Python binding](../python/albedo_plugins/mcp.py).

## Configure servers

The `mcp` settings section accepts `stdio` and `http` servers. Stdio requires
`command` and accepts `args`, `cwd`, and `env`. HTTP requires `url` and accepts
`headers` and `bearerTokenEnvVar`. Environment and header values can be literal
strings or environment references. Servers default to enabled. `enabledTools`
and `disabledTools` select tools. Startup and call timeouts default to 20,000
and 60,000 milliseconds. Both must be positive and at most 3,600,000
milliseconds. `retryMs` defaults to 30,000. See `server_decoder` and
`config_section` in
[extension.gleam](../extensions/mcp/src/albedo_ext_mcp/extension.gleam).

The daemon's `mcp` settings group saves definitions in `extensions.json` and
secrets in `creds.json`. It reaches the configured extension's checks through
its `McpServersPlugin`, described in
[plugins](plugins.md#mcp-settings-and-editor-probes).
[`servers.gleam`](../extensions/mcp/src/albedo_ext_mcp/servers.gleam) owns
`validate_settings`, server names, the URL rule, and the client transport.
Validation never resolves environment references. A transport resolves them when
it is built.
[`secrets.gleam`](../extensions/mcp/src/albedo_ext_mcp/secrets.gleam) reads a
server's `creds.json` entry. It refuses a `creds.json` that is not a regular
file, is larger than 1 MiB, or grants group or other permissions.
[`settings/settings.gleam`](../apps/albedo/src/albedo/settings/settings.gleam)
calls `validate` for each changed server and `check` when `validate_connection`
is true. It calls `signed_out` when a patch sets `oauth` to null. These checks
run while `mcp` is disabled. If no installed extension contributes the plugin, a
patch that saves a server fails with `503 mcp_unavailable`. Removing a server
still works.

An HTTP server's OAuth sign-in comes from `sign_in.resolve`. Its `keep` callback
writes the credential into the server's `creds.json` entry and keeps the
registration of an earlier sign-in. Its exchange checks the `issuer` on the
`oauth.Grant` it receives against the authorization server's issuer. See
[sign-in](auth.md#sign-in).
[`oauth.gleam`](../extensions/mcp/src/albedo_ext_mcp/oauth.gleam) owns
discovery, client registration, the token exchange, and the token a request
sends. A token response must name the `bearer` type, case-insensitively, or
leave `token_type` out; any other value, including one that is not a string,
refuses the token. Refreshes of one server are single-flight within the daemon.
Record updates hold the settings lock through
[`sdk/settings_documents`](../packages/albedo_sdk/src/albedo_sdk/settings_documents.gleam).

## Tools and lifecycle

The configured extension prepares an owned managed contribution. It saves the
last catalogue by server name and configuration fingerprint. An unavailable
server produces a warning. The session can refresh when its catalogue changes.
The host closes the connection when the contribution closes. Cold clients
monitor both the preparer and runtime before opening their transport, through
discovery and catalogue saving. Ownership transfers to a connector before
preparation returns. See `prepare` and `initialise_catalogues` in
[extension.gleam](../extensions/mcp/src/albedo_ext_mcp/extension.gleam).
[`bundle.gleam`](../extensions/mcp/src/albedo_ext_mcp/bundle.gleam) owns the
prepared bundle: preparation entrypoints, calls, adoption, close, and the
settings and editor probes.

Server names, descriptions, and results are untrusted data. A failed or
interrupted call may have had effects, so inspect those effects before retrying.
A server-reported error appears in `isError`. A host failure raises `McpError`.
See [extension.gleam](../extensions/mcp/src/albedo_ext_mcp/extension.gleam) and
[mcp.py](../python/albedo_plugins/mcp.py).
[`dispatch.gleam`](../extensions/mcp/src/albedo_ext_mcp/dispatch.gleam) builds
each call's request and refuses a result larger than 4 MiB. `bundle.call` runs
it in a worker that it kills 250 milliseconds after the operation's timeout. It
then closes that server's client, because a request the server never answered
leaves the connection in an unknown state.

## Upstream events

The configured MCP extension supports poll delivery from the
[Events beta specification](https://github.com/modelcontextprotocol/ext-events/blob/c77b84395eff0ae32f53b0516c2214fe276ed050/specification/beta/events/events.mdx)
at revision `c77b84395eff0ae32f53b0516c2214fe276ed050`. It requires a modern
`2026-07-28` server that advertises `io.modelcontextprotocol/events`. Albedo
does not send `events/*` requests to legacy or unadvertised servers. Push,
webhook, and editor-provided Events servers are not supported.

Use the session's Python binding:

```python
# Discover names, subscription input schemas, payload schemas, and delivery modes.
event_types = await mcp.events.list("github")
subscription = await mcp.events.subscribe(
    "github", event_types[0].name, {"repository": "owner/project"},
    max_age_ms=300_000,
)
await mcp.events.subscriptions()
await mcp.events.resume(subscription.id)  # after a pause, from the saved cursor
await mcp.events.unsubscribe(subscription.id)
```

Prefer a coarse subscription, such as all events for your PRs with server-side
filtering in its arguments, rather than one subscription for every PR. The
arguments and names in the example depend on what the upstream server
advertises. Albedo adds no GitHub-specific event names or filters. Pick a type
that lists `poll` in `delivery`. The first `events/poll` with a null cursor
establishes the subscription's starting point. `subscribe` is Albedo's local
API, not the webhook-only protocol method `events/subscribe`. The server
validates subscription arguments in that bootstrap request. Host failures raise
`McpError`. Calling `subscribe` again with the same server, name, and arguments
returns the existing subscription. It does not replace its cursor, configuration
fingerprint, or `max_age_ms`. Unsubscribe before changing those options.

[`events_rpc.gleam`](../extensions/mcp/src/albedo_ext_mcp/events_rpc.gleam) owns
these routes.
[`events_wire.gleam`](../extensions/mcp/src/albedo_ext_mcp/events_wire.gleam)
owns descriptors and occurrence decoding. The daemon, not the model, polls each
saved subscription. It starts a model turn only when a batch contains new
occurrences. Inputs use the existing [inbox](inbox.md) external-event delivery
path. They wait until the running turn ends, then join the next turn with other
waiting inputs. Occurrences are untrusted external data, not user instructions
or authorization to act. Follow-up tool calls still use ordinary MCP access.

[`events_manager.gleam`](../extensions/mcp/src/albedo_ext_mcp/events_manager.gleam)
owns one extra durable connection per `(session, server)`, shared by that pair's
subscriptions. It runs independently of the prepared tool bundle and Python
kernel. The daemon resumes saved subscriptions after restart, including idle
sessions. Once a second the manager reads which pairs have a subscription due
and wakes their workers. A worker with nothing due waits without reading
storage, and rereads its subscriptions once a minute so that it can close its
connection when none remain.

The manager asks the extension for each session's standing before it starts a
worker. Disabling MCP globally or for the session suspends polling, and so does
a moved or importing session. The manager asks a suspended session again after a
minute, so polling resumes within a minute of enabling MCP. A closed child or
peer takes no more mail, so the manager removes its subscriptions, paused ones
included, and frees their share of the limits. A sweep every ten minutes finds
closed sessions whose subscriptions are never due.

Every network step takes one of eight leases: opening and listing a connection,
and each single poll. The manager grants leases in the order workers asked, so a
pair with many due subscriptions or a slow server takes turns with the others. A
worker that waits a minute without a lease leaves its poll due.

Event-type list-change bursts retain one invalidation. The worker rearms its
callback before refreshing the descriptors, so another change during refresh
remains pending without an unbounded notification mailbox. A poll refused with
`HeaderMismatch` (`-32020`) lists the event types again and is asked once more
with the new descriptor. The manager stops before the store closes.

[`events_ledger.gleam`](../extensions/mcp/src/albedo_ext_mcp/events_ledger.gleam)
keeps session-owned subscriptions and cursors in `mcp_event_subscriptions`.
Cursor advancement, recent event IDs, and inbox insertion commit in one
transaction. A full inbox leaves the cursor unchanged so a later poll can retry.
Unsubscribing stops future intake but does not remove already queued input.
Subscriptions transfer with the session. A changed server configuration
fingerprint pauses the subscription rather than replaying a cursor against a
different server. Unsubscribe and subscribe again to accept the new definition.
`resume` refuses such a subscription for the same reason.

A `truncated: true` result means events may have been missed. Empty polls do not
wake the model, even when truncated. The gap flag remains visible through
`subscriptions()` and accompanies the next nonempty batch. Re-read authoritative
state with ordinary tools when that gap matters. A null response cursor means
the event type has no replay history, so events during a disconnect may be lost.
Such a type has no position to fall behind, so its `truncated` is ignored.
`max_age_ms` bounds replay according to the server's contract. It may itself
cause a reported gap.

Delivery is at-least-once. Albedo deduplicates up to the most recent 128 event
IDs per subscription, bounded to 16 KiB of ID history, not across subscriptions.
Replay outside that bounded window may repeat an occurrence. Empty batches still
persist their cursor. Defaults are 64 subscriptions per session and 1024 per
daemon, 16 KiB of arguments, 50 events per poll, and 256 KiB per poll response
and complete event catalogue. Discovery allows at most 256 types across 16
pages, within one server call timeout. Configure local subscription admission
limits in MCP settings with `maxEventSubscriptionsPerSession` (1..1024,
default 64) and `maxEventSubscriptions` (1..4096, default 1024). Paused
subscriptions count toward both limits. Lowering admission limits does not
delete existing subscriptions. Storage also enforces hard ceilings of 1024
subscriptions per session and 4096 per daemon on every insert, including
transfers. An import that would exceed a hard ceiling is refused rather than
silently left unpolled. Poll scheduling respects the server's `nextPollMs` above
a one-second floor. `hasMore` drains with that floor rather than a tight loop.
Transient failures back off up to five minutes. Terminal protocol failures pause
the subscription and expose their reason in `subscriptions()`. A refused sign-in
pauses both reconnects and polls. Fix what the reason names, such as signing in,
then call `mcp.events.resume(id)`: the subscription polls again from its saved
cursor. The pinned poll specification has no long-poll option. Long-polling
would need a later extension, not a different timeout here.

Follow the [shared storage and lifecycle rules](contributing.md) when changing
this path. Keep Events policy and SQL in the MCP extension, and use the SDK
inbox rather than adding another way to start a turn.

## Catalogue policy and cache

[`catalogue.gleam`](../extensions/mcp/src/albedo_ext_mcp/catalogue.gleam) owns
filtering, advertised identifiers, operation schemas, summaries, and context and
Python definition rendering. Operations and summaries stay typed inside the
runtime. Schemas retain the server's native JSON-compatible values without a
JSON text round trip. Keep feature policy here and follow the
[shared contribution rules](contributing.md#write-gleam-and-keep-values-typed).

Tool and resource list failures fail discovery. Resource templates and prompt
lists are optional and become empty on failure. Discovery preserves server order
and permits at most 256 selected tools per server. The joined catalogue permits
at most 512 operations and rejects duplicate advertised identifiers.
Descriptions and resource identifiers are bounded untrusted text.

[`param_headers.gleam`](../extensions/mcp/src/albedo_ext_mcp/param_headers.gleam)
validates `x-mcp-header` annotations and converts call arguments to header
values. HTTP discovery warns and excludes a tool with invalid annotations. Stdio
discovery retains that tool without mirrored headers.

`catalogue.encode` and `catalogue.saved` write and read the existing version 2
external-term cache through
[`albedo_bytes/term_codec`](../packages/albedo_bytes/src/albedo_bytes/term_codec.gleam).
The cache holds atom-keyed maps, not Gleam records. Keep that saved shape
compatible with existing catalogues. `saved` decodes safely, so it creates the
cache's atoms first; add any new key to `cache_atoms`.
[`catalogue_test`](../extensions/mcp/test/albedo_ext_mcp/catalogue_test.gleam)
fails when the encoder writes an atom the list leaves out. A cache decode cannot
catch this, because the module's literals already create those atoms.
`servers.fingerprint` keys each saved catalogue, so keep its term encoding
stable as well.
[`client.gleam`](../extensions/mcp/src/albedo_ext_mcp/client.gleam) owns each
connection's process and its stdio port, which it opens, writes and reads
through [`albedo_ports`](../packages/albedo_ports/src/albedo_ports.gleam). The
extension keeps no Erlang.
[`servers.gleam`](../extensions/mcp/src/albedo_ext_mcp/servers.gleam) resolves
daemon variables, executables, and the launcher path. A stdio server's port
unsets every daemon variable except a short safe list, then sets the server's
own. See `exact_environment` in
[`albedo_ports/subprocess`](../packages/albedo_ports/src/albedo_ports/subprocess.gleam).

## Preparation and connection ownership

[`preparation.gleam`](../extensions/mcp/src/albedo_ext_mcp/preparation.gleam)
owns cached versus cold discovery and bundle sequencing. A thrown cache save
closes the newly discovered client and earlier cold clients. Catalogue
validation precedes watcher and connector allocation. A failed connector handoff
closes completed connectors and clients still awaiting transfer.

[`connector.gleam`](../extensions/mcp/src/albedo_ext_mcp/connector.gleam) owns
connection, dial, refresh, waiter, and lifetime decisions. The connector process
in [`connection.gleam`](../extensions/mcp/src/albedo_ext_mcp/connection.gleam)
owns monitors and attempts, with typed messages. Each dial attempt retains its
client until client ownership transfer is acknowledged. The connector then
acknowledges the attempt before answering waiters. Obsolete dial results close
their own clients. A live connection remains usable during catalogue refresh.

[`watcher.gleam`](../extensions/mcp/src/albedo_ext_mcp/watcher.gleam) owns
reason accumulation, activity coalescing, and completion-relative probe backoff.
The watcher process in the same module probes offline servers only on session
activity, without an idle polling timer. Coalesced events retain the first
callback, and refresh runs only when a turn has ended. Reasons remain pending
until replacement.

Readiness, adoption, and runtime publication are separate acknowledgments. Close
uses bounded waits and can leave transport cleanup to owner-death handling after
forced connector termination. Do not interpret connector death alone as
confirmation that an external process has been reaped. Follow the
[shared lifecycle rules](contributing.md#preserve-extension-lifecycle-boundaries).

[`owned.gleam`](../extensions/mcp/src/albedo_ext_mcp/owned.gleam) starts the
connectors and the watcher. Each monitors the preparer and the runtime before it
initializes. Until the runtime adopts it, it answers only adoption and stop, and
its business messages stay queued. Only the runtime may adopt, and a repeated
adoption by the runtime succeeds. Adoption drops the preparer monitor; the
runtime's death still ends the process. `bundle.adopt` adopts the connectors in
order and then the watcher, stopping at the first refusal. `bundle.close` stops
them all within one shared deadline and is idempotent. Owned processes trap
exits, so a crashed dial or refresh worker settles its attempt, and killing a
connector also ends its linked workers.

`endpoint.Seams` names the discovery, client transfer, and connector start
points that the
[ownership tests](../apps/albedo/test/albedo/composition/mcp_ownership_test.gleam)
hold or fail. Production passes `endpoint.seams()`. Drive new lifecycle tests
through the bundle's API and these seams, not through process internals.

## Editor servers over ACP

`editor-mcp` obtains the editor's session overlay and uses `editor_mcp` routes.
Its overlay and catalogues live in daemon memory. Daemon settings take
precedence when an editor forwards a server with the same name. See
`editor_extension` and `prepare_editor` in
[extension.gleam](../extensions/mcp/src/albedo_ext_mcp/extension.gleam), and
[ACP](acp.md).

The editor can forward a stdio executable or a Streamable HTTP endpoint. HTTP
uses the configured MCP outbound route and requires an HTTP or HTTPS URL with a
host and without userinfo or a fragment. Header values are literal. The
transport owns framing, routing, and MCP protocol headers. Only credentials
supplied by the editor go on the request. The editor overlay uses no daemon
OAuth or configured credential lookup. The same definition drives candidate
probing, session calls, and reconnection. The client sends session cleanup
requests to the original endpoint without following redirects.

The shared server configuration types live in
[`sdk/editor_mcp`](../packages/albedo_sdk/src/albedo_sdk/editor_mcp.gleam).
`prepare_editor` calls `Preparation.editor_overlay`, which the host binds to
[`acp_overlay.resolve`](../apps/albedo/src/albedo/acp/acp_overlay.gleam). It
authorizes the marker and captures catalogue lookup and save operations for that
revision. The attachment owner rejects a save after the overlay changes. Keep
this captured capability through preparation rather than looking up a newer
overlay halfway through it.

## From Python

`await mcp.tools()` lists operations, `await mcp.search(query)` ranks them, and
`await mcp.describe(name)` returns a schema. `await mcp.call(name, arguments)`
calls an advertised name or `server/tool`. The binding also mints
`mcp.<server>.<tool>` methods from the catalogue at kernel boot. Operations
added later or whose names cannot be minted remain reachable through `call`. See
[mcp.py](../python/albedo_plugins/mcp.py).

## Outbound routing

The `mcp` [outbound route](network.md) applies to remote HTTP servers,
discovery, and OAuth. A client resolves it when it starts and keeps it until it
restarts. Stdio servers are not routed.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [ACP adapter](acp.md)
- [Skills extension](skills.md)
