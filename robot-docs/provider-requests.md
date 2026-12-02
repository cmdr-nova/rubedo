# Provider requests

The daemon records provider attempts separately from the conversation
transcript. [`requests.gleam`](../apps/albedo/src/albedo/storage/requests.gleam)
owns the row schema, prefix hashing, recording, and queries.
[`sdk/request_history`](../packages/albedo_sdk/src/albedo_sdk/request_history.gleam)
owns the `Prefix` value type and the selection of a session's latest completed
turn. These records support usage and cache analysis. They do not store request
bodies.

## What a row holds

A row identifies the session, request kind, profile, provider, account when
known, model, timing, outcome, and optional status and error. It can also
contain reported usage, cost, stream observations, and response identifiers.
Kinds include turn, summarizer, background, title, and side calls. `outcome`
bounds HTTP and provider error details to 2,000 text scalars before adding a
truncation marker. See
[`Call`, `outcome`, and `record`](../apps/albedo/src/albedo/storage/requests.gleam).

`record` returns a result, so a storage failure can prevent a row from being
recorded. A row starts with a null transcript sequence. `attach_in` can attach
it after the transcript row commits. Reported cost contributes to session spend
in the same store operation as the insert. Missing cost adds nothing.

## Prefix identity

[`prefix`](../apps/albedo/src/albedo/storage/requests.gleam) hashes the
instructions and tool definitions as the request head. It records the projected
input count and, when projection replaces history, the count replaced and a hash
of the replacement. `direct_prefix` describes calls outside session projection
without a replacement identity. When projection preserves the original inputs,
the model loop reuses their rendered history for both prefix tracking and the
provider request. These hashes help compare requests without storing their
bodies. They do not prove a provider cache hit.

`input_chain_from_head` starts the chain with the bytes of the hex head hash.
The model loop reuses the prepared head when it describes the same instructions
and tools. Calls given separate prefix metadata derive the chain from the
request they send.

## Reading requests and usage

[`page`](../apps/albedo/src/albedo/storage/requests.gleam) reads session rows
with an ID cursor and time filter. `requests.last_turn` reads the latest
completed turn row whose transcript sequence is attached, with the background
calls that repeated its prefix. It selects that turn through the same statement
as the narrower `request_history.last_turn` that extensions use, which reads it
through core's `Requests` operations
([core table operations](extensions.md#core-table-operations)). The
[session HTTP handler](../apps/albedo/src/albedo/http/http_sessions.gleam)
exposes the request listing. The
[usage-hours migration](../apps/albedo/src/albedo/storage/migrations/usage_hours.gleam)
defines an insert trigger that aggregates calls, errors, and token counts by
hour, profile, provider, account, model, and kind. See [quota](quota.md) for
separately polled provider readings.

## Usage totals

[`usage_hours.summary`](../apps/albedo/src/albedo/usage/usage_hours.gleam) reads
hourly aggregates into day totals and per-profile, provider, account, and model
summaries. It reports when its model or account lists are truncated. Day totals
include all matching aggregate rows, including rows omitted from those lists.
These are totals of recorded usage, not an independent measurement of provider
billing.

## Token counts

`Upstream.count` is a provider's own count of the input tokens a request would
take, asked of its count endpoint, or `None` for a route that has none. Nothing
estimates a count in its place.
[`sdk/token_count`](../packages/albedo_sdk/src/albedo_sdk/token_count.gleam)
posts the body the provider extension encoded and reads the number at the path
its `Endpoint` names; a refusal comes back as the provider's own error. An
endpoint says what a refusal means: `NotFound` marks the route absent for a day
on a 404 or 405, and `AnyRefusal` does on any refusal, for a credential the
endpoint is not documented to take. The two are remembered apart.

OpenAI profiles that speak Responses ask `/responses/input_tokens`, and Mistral
asks the same path with its history bridged to Responses items. Anthropic API
keys ask `/messages/count_tokens`. A Claude subscription asks the same on
`api.anthropic.com` in Claude's identity encoding, with its billing block's
placeholder digits and `AnyRefusal`. Vertex asks the model's `:countTokens` with
the Gemini contents, system instruction and tools.
[Google AI Studio](#google-ai-studio-wire) uses the native Developer API's count
wrapper. Bedrock asks `CountTokens` on bedrock-runtime with a Converse input or
Claude's InvokeModel body, signed over the exact body with the
[`aws_sigv4`](workspace-packages.md) package.

Antigravity, Codex, GitHub Copilot, OpenCode Go and Zen, and Perplexity count
nothing, and each says why where its upstream is built.

## Google AI Studio wire

The
[AI Studio wire](../extensions/google_ai_studio/src/albedo_ext_google_ai_studio/wire.gleam)
uses `models/{id}:streamGenerateContent?alt=sse` for generation. It reuses the
[Gemini request](../packages/albedo_gemini/src/albedo_gemini/request.gleam) and
[stream](../packages/albedo_gemini/src/albedo_gemini/stream.gleam) codecs for
history replay, tools, images, thinking, and usage. Replay keeps assistant text
and tool calls. It sends a placeholder instead of preserving a tool call's
native thought signature and does not replay signed thinking parts.

The `models/{id}:countTokens` request wraps the model, contents, system
instruction, and tools in `generateContentRequest` and reads `totalTokens`. Both
routes send the [selected key](auth.md#typed-key-accounts) in `x-goog-api-key`.

## Image generation

The
[Codex image driver](../extensions/codex/src/albedo_ext_codex/imagegen.gleam)
does not record its calls through `requests.record`. Image generation is
therefore absent from these request listings, recorded spend, and usage totals.
Missing image usage does not establish that a call consumed no quota or incurred
no charge. See [image generation](imagegen.md) for request identifiers and
recovery rules.

## Messages content blocks

Messages refuses an empty text block. Both Anthropic Messages encoders, the
shared
[request encoder](../packages/albedo_anthropic/src/albedo_anthropic/request.gleam)
and [Claude's](../extensions/claude/src/albedo_ext_claude/wire.gleam), build
their content from
[`albedo_anthropic/content`](../packages/albedo_anthropic/src/albedo_anthropic/content.gleam),
whose opaque blocks cannot hold one: `content.text` gives no block for empty
text, and `content.recorded` drops the empty text blocks a stream may record
when native replay sends the rest of a turn's blocks back as they were read.
Native replay is validated against the transcript first, so signed and redacted
thinking and matched tool calls stay native. An input with no block adds no
message, and a tool result with no content is the empty string. Stored history
is not rewritten.

An input's cache mark goes on the last block it encodes. `content.marks_tail`
decides whether a request's last input carries one, for the encoders and for
their `cache_marks` alike, so the marks the ledger records are the ones the body
sends.

## Responses system prompt

A Responses request carries the system prompt as a `developer` message at the
start of `input`, and sends no top-level `instructions`. GPT-6.2 and later
models place `instructions` after the input. A prompt sent there moves on every
turn, falls outside the cached prefix, and is billed in full on each request.
The leading message keeps it in the prefix. An empty prompt sends no message.

The [request encoder](../packages/albedo_openai/src/albedo_openai/request.gleam)
does this for every route built on it, including GitHub Copilot and OpenCode Go.
The [Codex wire](../extensions/codex/src/albedo_ext_codex/wire.gleam) sends the
whole prompt as that one message. The start every session shares
(`shared_instructions`) is then a common prefix of its text, so the prompt needs
no split. Chat Completions keeps the prompt in its leading `system` message. Do
not move the prompt back into `instructions` for caching. Use `instructions`
only for guidance that applies to one request.

Two paths still send `instructions`. The
[count body](../packages/albedo_openai/src/albedo_openai/count.gleam) does,
because counting caches nothing, and Mistral's count endpoint shares that body.
Perplexity's
[Agent API wire](../extensions/perplexity/src/albedo_ext_perplexity/wire.gleam)
also uses its own `instructions` field.

## Tool call replay

A provider can stream tool-call arguments that are broken JSON or not a JSON
object. The tool refuses the call, and the transcript keeps the call and that
result. Every encoder replays such arguments as an empty object, so a backend
that checks them does not refuse each later request in the session. Arguments
that are a JSON object are sent unchanged, and the stored replay is never
rewritten.

- The OpenAI-compatible
  [request encoder](../packages/albedo_openai/src/albedo_openai/request.gleam)
  sends `"{}"` through
  [`replay.repair`](../packages/albedo_openai/src/albedo_openai/replay.gleam),
  for Chat Completions, Responses, and the chat-to-Responses bridge.
  Perplexity's
  [wire](../extensions/perplexity/src/albedo_ext_perplexity/wire.gleam) uses the
  same repair.
- The Messages
  [`tool_use_block`](../packages/albedo_anthropic/src/albedo_anthropic/request.gleam),
  the Gemini-shaped
  [Antigravity wire](../extensions/antigravity/src/albedo_ext_antigravity/wire.gleam),
  and Bedrock's
  [Converse wire](../extensions/bedrock/src/albedo_ext_bedrock/converse_wire.gleam)
  send empty input.

## Retries after accepted timeouts

A timeout after the provider accepts a request allows one retry. The next
accepted timeout ends the call. When an intervening attempt breaks after
streaming output, the resumed call carries forward both the attempt number and
the accepted-timeout count. A successful response starts a fresh budget for the
next model step. See
[`retry_stream` and `go_on`](../apps/albedo/src/albedo/model_loop/loop.gleam).

## Transport

[`albedo_openai`](../packages/albedo_openai/src/albedo_openai.gleam) validates
client header values before transport. The pump in the
[`albedo_model_stream`](workspace-packages.md#current-packages) package,
[`albedo_model_stream/http`](../packages/albedo_model_stream/src/albedo_model_stream/http.gleam),
handles streaming exchanges over the `Transport` its caller passes: the
connection options and a cap every budget is held to.
[`network_context.transport`](../packages/albedo_sdk/src/albedo_sdk/network_context.gleam)
builds it in the sending process, with the cap `ALBEDO_PROVIDER_TIMEOUT_MS` sets
when that is set. Every provider wire passes `network_context.transport()` where
it calls `albedo_openai.exchange`, `http.exchange`, or `http.with_body`. The
[`albedo_http`](../packages/albedo_http/src/albedo_http.gleam) workspace package
is the streaming client, and exposes both ordinary receive and deadline-based
receive functions. Do not assume every stream wait has a timeout. See
[workspace packages](workspace-packages.md) for its interface.

The
[openai extension](../extensions/openai/src/albedo_ext_openai/extension.gleam)
tells an OpenAI-compatible endpoint who sent a turn or title request:
`user-agent: albedo`, as its `/models` request already says, and the session in
`session-id`. A gateway in front of several upstream accounts keeps a
conversation on one account and prompt cache by that header. A session id that
is not plain header text (letters, digits, `-`, `.`, `_`) sends no `session-id`.
The request body gains no field: a strict compatible server refuses fields it
does not know.

A caller opens a connection with `albedo_http.Options`: the route, the trusted
roots, and an optional admission check. The client reads no settings,
environment, or process state of its own. Provider requests and other albedo
traffic take
[`network_context.connection_options`](../packages/albedo_sdk/src/albedo_sdk/network_context.gleam),
directly or inside its `transport`, the calling process's
[outbound route](network.md) with the roots albedo's
[trust policy](../apps/albedo/src/albedo/network/trust.gleam) keeps, which the
host lends through [host resources](runtime.md#host-resources). Do not open
albedo's outbound connections with `albedo_http.options()`, which connects
directly and trusts OTP's store unfiltered.

The
[connection coordinator](../packages/albedo_http/src/albedo_http/connect.gleam)
dials a hostname over IPv4 first and over IPv6 beside it once IPv4 has failed or
has taken 250 ms, the connection attempt delay of RFC 8305. Both dialed at once,
a server that answers on both families saw a second connection beside most
requests, closed before a byte was sent. HTTPS selects the first connection that
completes certificate verification, so a failed or stalled TLS handshake on one
family does not discard a usable connection on the other. IP literals use only
their own address family.

The client owns the request flow, pooled reuse, the replay rules, and each
connection's state.
[`framing`](../packages/albedo_http/src/albedo_http/framing.gleam) reads
response bodies, and the
[connection pool](../packages/albedo_http/src/albedo_http/pool.gleam) keeps
finished connections for the next request to the same host, route, and roots.
[`albedo_http/body`](../packages/albedo_http/src/albedo_http/body.gleam) owns a
body's plan, its length, whether it may be compressed, and its streaming write.
A body is iodata that may carry a deferred part, read only while it is written,
and one digest part, computed over the whole body. Its writer reports a refused
send as `SendError`, so the error keeps the socket reason, and a broken body
rule as a typed `Invalid`. The
[native adapter](../packages/albedo_http/src/albedo_http_ffi.erl) keeps only the
receive that waits on one socket and the walk over untyped body iodata.

Albedo builds its two kinds of part on that interface. A stored image's payload
is a deferred part of its known base64 size, which
[`types.base64_string` and `types.data_url`](../packages/albedo_model/src/albedo_model.gleam)
place inside the encoded JSON, so a request holds at most one image payload at a
time. Claude's billing block carries a digest part through
[`attestation.spliced`](../packages/albedo_openai/src/albedo_openai/attestation.gleam),
whose `cch` digits are an XXH64 of the whole body. Encoded JSON passes a part
through untouched: the coalescer in
[`albedo_openai_ffi`](../packages/albedo_openai/src/albedo_openai_ffi.erl) keeps
any tuple as it is.

The client builds TLS options and reads the trusted roots only for HTTPS
connections. Plain HTTP connections do not need that initialization.

One monotonic deadline covers fresh connection establishment, including DNS,
TCP, TLS, and socket handoff. Cleanup confirms that losing attempts have stopped
before returning. Cleanup can finish after that deadline while workers are being
stopped. This budget does not replace the separate send, first-event, or
response-body budgets.

Every provider connection is marked DSCP CS1 (bulk) after it connects, `tos` on
IPv4 and `tclass` on IPv6, so routers that queue by DSCP and Wi-Fi's background
access category send games and calls ahead of large request uploads. A platform
that refuses the option leaves the connection unmarked. See `mark_bulk` in
[`connect.gleam`](../packages/albedo_http/src/albedo_http/connect.gleam).

A wire asks for a compressed request body with
[`body.zstd` or `body.gzip`](../packages/albedo_http/src/albedo_http/body.gleam);
the client compresses it once before taking a connection and adds the matching
`content-encoding`, so a pooled retry resends the same bytes. Only endpoints
known to accept it ask: the Codex backend with zstd, which its own CLI sends by
default; Responses on `https://api.openai.com/v1` with zstd, which OpenAI
documents; and Claude's Messages with gzip, which Claude Code sends. A body
carrying a deferred part, such as a stored image, goes out uncompressed, because
compressing it would hold every payload in memory at once and base64 images
barely shrink.

The coordinator owns the attempt processes, their cleanup, socket handoff, and
connection selection policy. Each attempt dials, upgrades to TLS and checks an
IP literal's certificate through direct gen_tcp, ssl and public_key bindings in
[`connect.gleam`](../packages/albedo_http/src/albedo_http/connect.gleam).
Attempts must not send HTTP requests. Only the selected connection reaches the
request guard and HTTP writer. Preserve certificate and hostname verification,
pool ownership, and the rule that guarded requests never replay implicitly when
changing this path.

A provider's [outbound route](network.md) is its extension id's. Tunnel
negotiation precedes destination TLS verification, and pool keys distinguish
routes and trusted roots.

## Antigravity metadata

The
[Antigravity wire encoder](../extensions/antigravity/src/albedo_ext_antigravity/wire.gleam)
derives each session's cascade UUID from the Albedo session ID. Each session is
its own root cascade, including forks and child sessions. The cascade UUID also
starts the agent envelope's `requestId`. The
[provider adapter](../extensions/antigravity/src/albedo_ext_antigravity/extension.gleam)
keeps that envelope ID across a signature-only resend.

The
[counter owner](../extensions/antigravity/src/albedo_ext_antigravity/counter.gleam)
stores a random trajectory UUID and the next request index in
`antigravity_request_state`, which Antigravity declares as its table.
`ModelContext.storage` and `web_search.Query.storage` supply Antigravity's
storage handle without allocating state during model resolution. Each attempted
agent envelope reserves an index on the database writer before encoding and
sending. Its `request_id` label is `<trajectory>-<index>`, starting at zero.
Signature resends, quota retries, and Antigravity searches each reserve another
index. Titles do not. A crash or encoding failure may leave a gap. SQL errors
and exhaustion prevent that send rather than resetting the counter. Losing the
store stops the caller through the existing store failure boundary.

The row survives restarts and history projection. Session deletion removes it.
[Transfers exclude it](../extensions/antigravity/src/albedo_ext_antigravity/transfer.gleam)
because the source can still send after export. A target with no local row
starts a new trajectory at zero; an existing local row resumes its own
trajectory and index. Cascade and session IDs stay unchanged across the move.
There is one row per provider conversation identity, not per attempt. Synthetic
[proxy identities](proxy.md#state) have no session-deletion lifecycle, so their
counter rows remain in that daemon's database.

The outer agent step still starts at one and counts model turns in supplied
input. It is not the request counter and can shrink after projection.
`sessionId` is now signed FNV-1a64 over the UTF-8 Albedo session ID. This
changes the previous SHA-derived wire value for existing sessions. The native
client's hash seed is unknown; Albedo uses its own session identity rather than
a shared constant from a capture. Counter semantics are Albedo's explicit
reservation policy, not a recovered native retry protocol.

[Session naming](../apps/albedo/src/albedo/session/session_naming.gleam) sets
[`Options.purpose`](../packages/albedo_model/src/albedo_model.gleam) to
`SessionTitle`. Antigravity encodes it as `requestType: checkpoint` with a fresh
`checkpoint/<uuid>` request ID and omits agent lifecycle labels. Other requests
default to `agent`. Purpose does not select a model or change instructions,
tools, or input. It is not a generic JSON request field for other providers.

The
[identity module](../extensions/antigravity/src/albedo_ext_antigravity/identity.gleam)
uses the hub user-agent family and the reference darwin/arm64 platform. The
fallback release is 2.32.1, paired with build 1021296516. Only that release gets
a `cl` field. Other cached or overridden versions omit it rather than claiming
an unrelated build.
[Model discovery](../extensions/antigravity/src/albedo_ext_antigravity/discovery.gleam)
still refreshes the version from the public updater manifest.
`ALBEDO_ANTIGRAVITY_VERSION` overrides the inference and sign-in version, not
discovery's manifest version.

These choices do not establish provider acceptance or prevent account
restrictions. Preserve the
[provider and retry boundaries](contributing.md#preserve-provider-and-retry-boundaries)
when changing this metadata.

## Mistral wire projection

The
[Mistral wire module](../extensions/mistral/src/albedo_ext_mistral/wire.gleam)
normalizes streamed thinking parts, projects replay for the current reasoning
effort, and maps tool IDs before using the shared Chat Completions codec. It
leaves stored replay unchanged. The
[sign-in module](../extensions/mistral/src/albedo_ext_mistral/sign_in.gleam)
builds the browser sign-in's requests and PKCE pair, checks that returned URLs
stay under the console, builds the stored key account, and runs the status poll.
See [sign-in ownership](auth.md#sign-in) for deadlines, input wakes, and
cancellation.

## Claude image uploads

[`claude/files`](../extensions/claude/src/albedo_ext_claude/files.gleam) owns
Files API multipart requests, response IDs and expiration, and inline fallback.
It uses SDK HTTP requests and four linked concurrent workers. A reader or upload
failure leaves that image inline while successful uploads remain reusable.
Stopping the caller stops its workers. A stopped batch does not publish partial
cache state. The provider extension still supplies the account identity,
credential header, and approved endpoint. Uploads do not choose another
credential destination.

The persistent `claude-files.json` format remains an account object containing
content keys and entries with `id`, `bytes`, and optional millisecond
`expires_at`. Content keys hash the base64 payload. Fresh callers reuse saved
handles. Expired handles and unreadable caches fall back inline. An unreadable
cache is left unchanged. Newly uploaded handles become visible only after a
successful cache write. A failed write leaves those images inline.

The shared
[`albedo_file.with_lock`](../packages/albedo_file/src/albedo_file.gleam)
protects short cache reads and merges. Image readers and HTTP uploads run
outside that lock. A separate home-wide upload slot admits one batch with four
workers; its lock waits `Within` 50 milliseconds for this optional work. A busy
slot leaves missing images inline. Empty and fully cached requests skip upload
admission. Locks are daemon-local and independent of credential transactions;
they do not coordinate separate OS processes.

A file-related 4xx rejection quarantines the caller and advances the account's
in-memory generation under the cache lock before attempting a purge. Uploads
capture that generation and discard results if it has changed before the merge.
Fresh reference tokens also reject old results after generation storage is lost.
A failed purge still fences earlier uploads, although existing saved handles may
remain available to other callers. Other accounts survive the purge. Later
callers may upload fresh handles; caller-local quarantine ends with its process.

Wire encoding loads one fresh account snapshot per request and projects all
images from it without further disk reads. A later request observes sibling
purges. This snapshot cannot revoke a request that has already been assembled.
Keep this persistent cache with its feature owner; transient memo entries do not
replace it.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Models catalog](models.md)
- [Quota](quota.md)
