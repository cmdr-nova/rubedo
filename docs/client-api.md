# Client API ownership

The Go [`daemon` package](../cli/internal/daemon) adapts daemon protocol 5.
Application commands and TUI screens call named operations and receive typed
results. Generated code constructs routes and queries. The adapter checks
responses, bounds decoding, and chooses recovery policy. [OpenAPI](openapi.yaml)
defines the wire format, and [HTTP API behavior](http-api-design.md) defines
request ordering, retry rules, and recovery.

## Request flow

Opening a context page follows this flow:

1. The screen calls `GetContextSnapshot` to read the latest prepared snapshot.
2. The screen calls `GetContextPage` with that snapshot ID, section, and page.
3. The adapter validates the response and returns a typed page or an error.
4. A typed UI message carries the result to the screen. The screen owns
   selection, rendering, and rejection of outdated replies.

Reading context does not prepare a model request. If the snapshot changes, the
client reads the new summary before requesting its pages.

## Code organization

Each domain keeps its operations and application-facing types together. The
[protocol package](../cli/internal/daemon/protocol/) holds wire types and HTTP
request builders generated from OpenAPI with pinned `oapi-codegen`. Shared
declarations live in `api.gen.go` and each domain has its own file. Conversion
stays inside the adapter. The
[API contribution guide](contributing-api.md#implement-the-client-boundary)
gives the generation command and required checks.

The [generator](../cli/tools/apigen/main.go) runs in `cli/tools/apigen`, outside
the CLI dependency graph. It projects OpenAPI 3.2 to 3.1 in memory for
`oapi-codegen`, selects raw JSON for unions, and preserves nullable field tags
for adapter validation. It omits Go bindings for operations marked
`x-albedo-go-client: false`, as the
[generator README](../cli/tools/apigen/README.md) describes. The OpenAPI
specification remains authoritative.

The Go adapter keeps transport, decoding, and receipt recovery private to the
`daemon` package. It owns these responsibilities:

- Bounded response reads.
- Semantic validation.
- Authentication recovery.
- The `/events` WebSocket and replay.

Session stream parsing stays separate from chat operations, and
extension-specific result bodies remain explicit `json.RawMessage` values.

Local discovery and daemon launch stay separate from API calls. API recovery
never launches or replaces a daemon. The interactive CLI still offers to keep or
restart a running daemon, and replacement requires the user's choice.
[Daemon lifecycle](daemon-lifecycle.md) describes startup and operator
overrides.

## Changes and recovery

[`connection.go`](../cli/internal/daemon/connection.go) owns endpoint binding,
credentials, compatibility, rediscovery, and HTTP requests. It verifies a
replacement endpoint before installing it in the connection. The event socket
uses the same binding for endpoint selection and recovery.
[`session_stream.go`](../cli/internal/daemon/session_stream.go) owns session
event delivery and decoding, and the
[`websocket`](../cli/internal/daemon/websocket/websocket.go) package holds the
hand-written RFC 6455 framing the event socket uses.

### Live follows

The Go client follows sessions and the session collection over the daemon's
multiplexed `GET /events` WebSocket. One `Connection` holds at most one socket,
dialed with the connection's bearer token on its first follow and closed when
its last follow leaves. The dial recovers a refused token or a lost daemon once,
as a read does. `ChatClient.Stream` and `StreamAgents` keep their signatures:
each call is one keyed follow, and a follow ends when the daemon sends `end`
(the call returns nil), a `failure` (an `APIError` carrying its code), or the
socket fails.

A caller can cancel while [the event hub](../cli/internal/daemon/connection.go)
is opening a socket for another follow. Cancellation before admission sends no
subscription and leaves the other follows running.

One reader goroutine routes frames by key into a per-follow queue of at most 64
batches and 4 MiB, and each caller decodes its own batches. A caller that falls
behind that bound does not stall other follows: the client stops that follow,
the caller consumes what was already queued, and the call returns a transient
`StreamError`. As after the daemon's own overflow, the caller resumes from the
last batch it fully consumed. Losing the socket, or 45 seconds without a frame
(three missed keepalives), ends every follow the same way, and each resumes on a
new socket. A malformed frame ends every follow on the socket as a protocol
failure. Failure codes the daemon refuses with HTTP 429 or 503, such as
`follow_limit` and `daemon_unavailable`, are transient, and other codes are
terminal.

### Configuration and retries

Typed patches preserve omitted fields, explicit removals, and false values.
Configuration writes use the observed resource validator, so a stale screen
cannot silently overwrite a newer edit.

Reads can rediscover the daemon and retry within the caller's deadline.
Identified creation and input recovery retain the original ID and encoded
intent. Other mutations do not automatically replay after a lost
acknowledgement. Canceling a request does not cancel accepted input, interrupt a
turn, or stop a shared daemon.

### Streams, history, and tool progress

Session follows use an actor generation and sequence. The client saves both only
after delivery succeeds. A reset replaces visible history and live progress,
while older durable history remains available through paging. Collection follows
carry invalidations, and both initial reset and overflow require an
authoritative refresh.

History entries retain their durable `id` and `position`. Clients merge repeated
entries by ID, including overlap between live delivery and older pages.
Identical text from different entries remains distinct. Empty assistant provider
records do not settle a streamed reply or consume its duplicate match.

The `turn_type` field distinguishes agent mail from user input. Optional `mail`
metadata supplies the mail ID, sender session ID, sender label, and kind.
Clients use the structured sender label and fall back to `"Agent"` instead of
parsing display text.

The daemon owns bounded tool progress and argument parsing. Clients validate and
render the normalized updates. Preview offsets count decoded Unicode scalar
values. Full arguments, results, and recorded traces remain in durable history.

## Storage reports

`albedo storage` reads the authenticated `/storage` resource through
[`GetStorageReport`](../cli/internal/daemon/history.go). The adapter traverses
report pages, while the daemon inspects its own files and database. Online
clients need neither Python nor filesystem access.

Proven absence or a stale discovery record selects read-only local diagnosis.
Authentication, protocol, health, and transport failures remain errors.
`--offline` deliberately selects local diagnosis, which inspects a temporary
database and WAL copy without changing the installation. If a required schema
column is unsupported, local diagnosis fails rather than producing incomplete
totals. Cleanup requires the local ownership lock and rechecks approved
candidates before deleting files.

`GET /storage/compression` says whether the transcripts saved before the daemon
compressed new ones are compressed. While `status` is `undecided`, a client may
ask a person and send the answer with `PUT`. The daemon never compresses them on
its own.

## Related guides

- [Change the HTTP API](contributing-api.md) sets contribution rules and
  validation requirements.
- [API behavior](http-api-design.md) defines server ordering and recovery
  contracts.
- [Terminal client](../robot-docs/tui.md) covers UI state and asynchronous
  replies.
- [Web client](../robot-docs/web.md) covers browser adaptation and the local web
  server.
- [Daemon lifecycle](daemon-lifecycle.md) covers discovery and process
  ownership.

## Conditional configuration edits

Configuration reads and patches use `/sessions/{id}/configuration`. A patch
returns `SessionConfigurationChange` with the canonical resource along with the
desired and loaded composition revisions. The patch neither encodes history nor
reloads the session. Callers retain the validator they observed, and a stale
edit returns `412` rather than retrying against a newer validator. Callers with
no prior observation read configuration once before writing and use the returned
resource.

Generated Go patch fields distinguish omission, a value, and nullable removal:

- Use `SetPatch` for nonnullable fields.
- Use `SetNullablePatch` for nullable values.
- Use `ClearPatch` only for nullable fields.

Go serializers omit zero optional fields and always send required fields. The
operation schema determines which values are in bounds. Container serializers
preserve `false`, zero, empty strings, and empty collections. Response types
retain their ordinary representation, and TypeScript keeps its native
`undefined`, `null`, and value semantics.

`NewCompaction`, `SubmitCompaction`, and `ReadCompaction` retain immutable
action identity across uncertain delivery. The convenience compaction call polls
the receipt and returns an uncertain error carrying that handle if its wait
ends. See [recovery workflows](http-api-workflows.md).
