# Provider requests

Every provider call the daemon makes leaves one row in `provider_requests`, a durable account of what the transcript cannot say later: what the request cost, which account served it, how it ended, and what its prefix looked like. This is the recording half of cache- and quota-aware compaction; the analysis (a meter estimator and λ) is derived from these rows on demand, so nothing beyond them is stored.

Rows are written by the worker that streams the call, one per upstream attempt (up to 8, doubling from 250 ms, for transport failures, timeouts, an early end, a mid-stream `Overloaded`, and HTTP 502-504, 520-524 and 529 (a plain 500 is not retried); 429s belong to account rotation): a turn retried after a gateway hiccup leaves the failed attempt and the successful one as separate rows. Recording must never fail a turn — a failed row write is logged and swallowed, and the call proceeds.

A timeout says where the request was (`types.Timeout(phase, waited_ms)`): connecting, awaiting headers, awaiting the first event (headers came, no event yet), or streaming. Only the first two get the whole ladder. Once headers arrive, the provider has accepted the request and is generating it and billing for it, and the identical request most likely goes quiet for just as long again (argon thinking silently past the budget did this six times in a row). So a call is retried after such a timeout once (`loop.accepted_timeout_retries`), and then the turn fails with `<model> produced no output for N s after the provider accepted the request; …` (or `stopped streaming for N s` when it had streamed). The row's error reads `Timeout <phase> after <ms> ms`. Rows written before phases were recorded say just `Timeout`.

A completed turn with no visible reply and no tool call (Gemini routes sometimes stop after thinking alone) is not committed. The loop sends the request once more with a nudge appended as a trailing user input (`loop.speechless_nudge`, never stored in the transcript), instead of re-sending it unchanged: oh-my-pi refuses to replay a thought-only stop because it buys another full reasoning pass, and gemini-cli nudges the same way. The first call's row stays `ok` with a null `seq`. If the nudged call is speechless too, it is committed and the turn fails with `<model> ended its turn without a reply or a tool call, even when asked again`.

## HTTP header validation

The native `openai_api/albedo_openai_transport.open/5` validates supplied headers
before acquiring a pooled socket or opening a connection. Header names must be
nonempty HTTP tokens. Values must contain no carriage return or line feed.
The transport preserves valid names and values, including signed `Host` and
custom header values, without trimming or rewriting them.

Both `transport.open` and `transport.open_method` return `InvalidHeaders` for
invalid headers. The shared `stream_http` pump maps this to the nonretryable
`InvalidRequest("invalid HTTP headers")` for streaming and synchronous bodies.
The message contains no header names or values. MCP uses the same validation
and reports `"the MCP request headers are invalid"`.

## What a row holds

- `session`, `seq` — the conversation, and the transcript row the call produced: the first assistant row of the response that turn committed (for a tool-call turn, the row carrying the call itself, not the tool output after it). The row is written when the call ends; its `seq` and the session's usage are saved in the transaction that commits the response, so a response costs one commit beyond the request row. `seq` is null when the call produced no transcript row: a failed call, or a compaction summary, which writes strategy state instead of the transcript.
- `kind` — `turn` for the model/tool loop, `summarizer` for the compaction summary call, `background` for a call an extension sent on the idle session, such as a [cache-warming](cache-warming.md) ping. A `background` row never attaches a seq: background calls commit nothing.
- `profile`, `provider`, `account`, `model` — the saved profile the request went through, `protocol:endpoint` as it was reached, the non-secret label of the account that served (an account id, email, saved key label, or environment variable label; null when the provider has no account pool), and the model.
- `startedMs`, `finishedMs` — when the attempt ran.
- `outcome`, `status`, `error` — `ok`, or `error` with the HTTP status and a truncated error body, so a 429 is a quota reading.
- token counts as the provider reported them: `inputTokens`, `cachedInputTokens`, `cacheCreationTokens`, `cacheWrite5mTokens`, `cacheWrite1hTokens`, `outputTokens`, `reasoningTokens`. Unreported counts are null, not zero.

The Responses reducer keeps the first response id a stream names and ignores a later, different one. OpenAI reuses its id; GitHub Copilot mints a fresh opaque id per event, and the terminal event is where that route's usage arrives, so treating the change as a broken stream discarded the turn's counts.

Providers report these differently and each adapter fills what it can: Anthropic's `cache_creation.ephemeral_5m_input_tokens` / `ephemeral_1h_input_tokens` become the TTL-split writes; OpenAI's `completion_tokens_details.reasoning_tokens` and the Responses API's `output_tokens_details.reasoning_tokens` become reasoning; Antigravity's `thoughtsTokenCount` is reported as reasoning while output keeps folding thoughts in, as before.

The stoppable stream helper returns the served account label and explained error with its result. The worker reads those returned values when recording the row; process-local rotation state remains in the helper that streamed the request.

## Usage timing

The session's usage for a turn's call reports the span of the attempt that succeeded as `elapsed_ms`, and its output tokens over that span as `tokens_per_second`. A re-emitted usage keeps its call's span; a compaction estimate made no call, so it has none.

## Cache misses

A turn's usage carries `cache_miss_tokens` when its call read much less from cache than the call before it left cached and nothing explains it, or `cache_drift_tokens` for the same loss when albedo caused it. The CLI adds the turn's totals to its signoff line (`34k miss`, `110k drift`). Both are read off two ledger rows (`requests.cache_loss` in `daemon/requests.gleam`, called from `harness/loop.gleam` once the call's row exists):

- the previous call is the latest completed `turn` or `background` row of the session; what it left cached is its cache reads plus what it wrote under its marks, or its whole prompt for a provider that reports no writes;
- the call lost that much minus what it read, and it counts when the loss is at least 8192 tokens and over a twentieth of its prompt. the floor clears the rounding providers do: argon caches in blocks of about 2k, flash loses up to about 6k to rounding at any size, Claude's reads are exact;
- it stays quiet when an explanation exists: another model or effort (an Antigravity Claude effort tier is its own model behind one name; a Gemini effort switch keeps its variant), head (instructions or tools) or projection (a compaction rewrote the history), a history no longer than before (a rewind), a gap since the previous call at least as long as the cache's first fade step (`cache_fade.whole_for_ms`, so the footer countdown already said so), or a previous call that read nothing from cache;
- the loss is a drift when the two rows' `inputChain`s disagree at a position both kept: the call did not repeat the history the previous call sent, so the provider had nothing to match. otherwise it is a miss, the provider's. rows without a chain, or a call that kept none of the previous call's positions, cannot tell, and count as a miss.

The loss is saved with the session's latest usage and, like the rest of it, sent again when a client attaches. A turn's signoff sums its calls' losses once each, keyed by the usage's `observed_at`.

TODO (in code): a per-model floor from each cache's block size.

## Prefix identity

What makes cache analysis possible without storing requests. Each row records:

- `headHash` — SHA-256 of the request head: instructions plus tool schemas. One head, one hash.
- `inputs` — how many projected inputs the request carried.
- `replaced` and `projectionHash` — the projection identity. The loop knows how many original inputs the projection replaced (`original length − shared suffix with the projection`); the row carries that count and a hash of the replacement part that stands in for them.
- `strategy` — the active compaction strategy name, when one prepared the request.
- `effort` — the reasoning effort the request asked for, null when it set none (and on rows written before it was recorded).
- `cacheMarks` — where the request asked the provider to end a cached prefix, and for how long, in prefix order: `{"through": "tools" | "shared" | "system" | "input", "index"?, "ttlSeconds"}`, where `index` is the projected input the prefix runs through. Claude requests mark the last tool, the shared start of the system prompt, the system prompt, and the last input (unless it is a replayed assistant turn) for one hour. So do Claude models on the Anthropic Messages route behind GitHub Copilot (one hour, `extended-cache-ttl-2025-04-11`, measured to be honoured) and behind OpenCode Go (five minutes, the only lease its route keeps); both cache nothing without a mark, so an unmarked request paid full price for the whole prefix on every call. The shared start (`Options.shared_instructions`) is the base prompt and tool docs before the workspace's context (memory, skills, AGENTS.md), which differ between sessions; ending a prefix there lets a new session read it from another session's cache instead of writing it again. A session whose last turn is still cached as one system block keeps that layout until the cache lapses. Codex has no marks but caches by prefix in the order instructions, tools, input, so there the shared start stays the instructions and the workspace's context opens the input as a developer message (`request.layout`), the way Codex CLI sends AGENTS.md, which puts instructions and tools in front as one piece. Codex still routes each session by its own `prompt_cache_key`, so another session's copy of that piece is only found when both land on the same machine. Other Responses servers keep the instructions whole, since not every one takes a developer message. Chat Completions keeps one system message: where a server's template puts the tools relative to a second system message varies. On every protocol the memory snapshot comes after all of that, as the opening user line and assistant reply of the conversation (robot-docs/workspaces.md), because it changes more often than anything else the session starts with. Usage splits cache writes by TTL but not reads; with the marks, a read's TTL follows from which marked prefix it covers. Providers that cache on their own (the OpenAI protocols) get `[]`.

- `inputChain` — a cumulative SHA-256 over the request: the head, then each projected input folded in order. The row keeps the running hash (12 hex digits) after every 16th input and after each of the last four, as comma-separated `position:hash` pairs, so a row costs a few hundred bytes however long the history. A request that continues an earlier one repeats the earlier request's hash at that request's last position (inside a tool loop the follow-up is the earlier request plus two inputs, so the last four positions cover it); the first position where two rows that should agree differ bounds where their prefixes drifted. This is what separates a provider-side cache miss (chains agree, `cachedInputTokens` is null or zero) from our own prefix changing (chains disagree). It hashes our projected inputs, not the provider wire body, so it cannot see a difference that only the provider encoding introduces. Null on rows written before it was recorded.
- `firstByteMs` — the delay to the response headers, null when none came. A timeout with headers and no events was accepted and then silent; one without headers never got an answer.
- `cost` — the cost that the provider reported for the call, in US dollars, as the figures that it named. The row keeps them as JSON: `{"charged_usd"?, "counted_usd"?, "listed_usd"?}`. The figures are not the same money, and a total adds only an equal figure: `charged_usd` is the amount that the call took from a balance or a key. `counted_usd` is the amount that it drew from a plan that is already paid for. For example, a GitHub Copilot AI credit or an OpenCode Go allowance. `listed_usd` is the list price of the model for a call that cost nothing. One call can name several figures at the same time, and the row keeps all of them. To change the view later, no frame must be read again.

  GitHub Copilot reports `copilot_usage.total_nano_aiu` at the top level of the frame that carries its usage. The unit is a billionth of an AI credit, and one credit costs one cent. `github_copilot/wire.cost` therefore divides by 1e11, and the figure is `counted_usd`. A per-token gateway, such as OpenRouter, LiteLLM or OpenCode, names `cost` in the usage object that it keeps, which is `cost.gateway`. For a figure that a route keeps at a path of its own, use `cost.price_at`. OpenCode adds `opencode` next to `cost`: `allowance` is the amount that the call counted against the monthly limit of a Go plan, and `list_cost` is its list price. A covered call then has both figures while `cost` is zero. A zero is never a figure: OpenCode writes `cost: 0` for a call that the plan covered and names the allowance instead. A route that names no price reads none. The dialect gives its reducer the reader for its own route, and gives `cost.none` to a route that names nothing. The shared transport then knows no field of a provider. It does not read a figure from an arbitrary gateway of a compatible endpoint either.

  Each figure belongs to one call and is not cumulative: rows of the same session go up and down with the size of each call. A figure of one call stays here, where the analysis of the ledger reads it, and a client never sees it. A client sees `spent` of the session: the total over every call that it made, added per basis. It is in the `usage` of the session resource and of the `usage` event. The daemon adds it in the transaction that records each row. A retried attempt, a summarizer call and a cache-warming ping all count. It follows the session and not a model or a prompt: a model switch or an extension reload keeps it. The total has its own column, `sessions.usage_spent`. The session actor reads it from the store when a committed call's response is recorded (`remember_usage`), and again when a run ends (`synced_spend`), which is what settles the calls that committed nothing: a failed attempt, a background call, a summary. It never comes from the metadata that a call reported, which measures only that call: a turn can run for hours, so a client must see what it has spent while it runs, not only once it ends. A call that no turn committed then still shows, and a reload that clears the figures of the last call keeps it. `{"usd", "basis"}` derives `usd` once, with `cost.amount`: `basis` names the figure (`charged`, `counted`, `listed`), and `usd` is the charged figure, then the counted figure, then the list price. The value is null when the provider has named no figure yet. A row that was written before the ledger kept the figures names no figure, so it adds nothing to the total.
- `totalTokens`, `responseId`, `modelVersion`, `traceId` — what the response said about itself, when the provider says it (the response id from any provider that streams one; Antigravity also reports `totalTokenCount`, which counts thinking that `thoughtsTokenCount` can leave out, `modelVersion`, and the envelope's `traceId`). A failed attempt's token counts are the last usage its stream metered: Gemini routes report usage on intermediate chunks, so a call cut off midway still says what it cost. Before this, failed rows had null counts.
- `stream` — what the attempt streamed before it ended: `firstEventMs` (delay to the first event, null when nothing arrived), `events`, and the bytes of `thinkingBytes` and `outputBytes` (text and call arguments) the events carried. A call that timed out with `events` 0 said nothing at all; one with thinking bytes was reasoning when the connection was abandoned. Null on rows written before streams were traced.

Within one projection the request is append-only, so equal head hash plus equal projection identity means a warm prefix; a changed projection identity means a rewrite that invalidated the cache. A summarizer call carries its own request's head hash with `replaced` and `projectionHash` null: its history is exactly what it says. One that replays the session's request (robot-docs/compaction.md) has the turn's head, so its cached input shows how much of that request the provider still held.

## Local API

`GET /sessions/{session_id}/context?view=requests` reads paged provider
request records from the store. `after` is a durable request-record ID.
Optional `since_ms` is a nonnegative Unix timestamp in milliseconds: only
attempts finished at or after it are returned. Records remain oldest ID first.
Opaque `next` continues the same query; repeat its filters, including `since_ms`,
and limit unchanged. Prepared context views reject `since_ms`. The route
requires the daemon token.
These records and the server's quota observations use the same stored facts.
See the [HTTP contract](../docs/http-api-design.md#prepared-context-and-request-records)
for fields and bounds.

## Usage totals

`daemon/usage_hours` owns the `usage_hours` table, created with the core schema,
and `GET /usage`. `migrations/usage_hours` backfills it once and installs the
`provider_requests_usage` insert trigger in one transaction, so the totals are
never half built; the trigger's presence is the marker, as with
`session_profiles`. Every locally executed attempt, including failed,
summarizer and background attempts, updates its UTC hour in the same transaction
as its request row. Totals have no session foreign key and survive deletion.
Newly imported history is skipped while its session has stage `importing`;
future calls after activation count here. Hourly totals are daemon-local and
excluded from transfer. Initial backfill includes all retained history;
requests imported before this upgrade have no reliable execution provenance.
The initial backfill scans the request ledger once and is atomic (about 2 s
cold for 68k requests in a 1.9 GB home). It cannot recover history deleted
before the first upgrade. Profiles are as recorded: renaming a profile starts
a new line rather than moving its past use.

Reads cover at most 90 days, ending with the client's today (an hour stamped
later, after the clock was set back, is in no list until its day comes), and
return one reader snapshot: daily totals, the busiest 100 model/profile/account
lines and the first 200 distinct scopes, with truncation flags for the latter
two. Provider/account filters never narrow the scope list, and match the
identities recorded on each request, not current login handles or profile pins.
The table preserves historical aggregates rather than retaining request bodies;
cardinality grows by active hour/profile/provider/account/model/kind
combinations. There is no new raw-request retention or periodic writer.

## Transport

`openai_api` speaks HTTP/1.1 itself (`albedo_openai_transport.erl`) over a socket the process streaming the call owns: plain TCP for `http`, and for `https` TLS verified against `albedo_trust:cacerts()` with HTTPS hostname matching, SNI for named hosts, and ALPN offering only `http/1.1`. Each packet wakes only that process; no connection process sits between the socket and the reducer. The socket closes when its owner exits, and a host header the caller passes (Bedrock signs its own) replaces the one the transport would add.

`albedo_trust` owns the roots every daemon TLS client trusts (this transport, `albedo_http`, and https MCP servers, which go through this transport): the OTP system store without the roots on its block list, matched by the SHA-256 of their public key. A platform can distrust a root in its own verifier and still leave it in the store OTP reads (macOS revokes in trust evaluation, so `cacerts_get` keeps returning it), so an incident's roots go on that list; today it holds emSign ECC Root CA - G3 and AAA Certificate Services, which signed eMudhra's leaked intermediates (2026-10). Keys are read with OTP's lenient decoder, the one TLS uses, so malformed certs are matched too; a cert even that decoder cannot read is left out, since nothing can show it does not hold a blocked key. A bundle named by `SSL_CERT_FILE` is read one PEM block at a time (`certificates/1`), so a block that does not decode is skipped rather than failing the whole filter, which would hand the programs albedo starts the unfiltered file. Model tools and the discord bot get the same roots through `SSL_CERT_FILE`: `albedo_trust:environment/0`, which `albedo_python:clean_environment/0` and `albedo_discord` add to the environments they start, points it at a PEM under `$ALBEDO_HOME/cache/`, built from the store, or from the bundle the daemon's own `SSL_CERT_FILE` names with the same roots left out, so OpenSSL in the kernel and its jobs (Python's `ssl`, curl) refuses those chains too.

An exchange's `timeout_ms` bounds connecting and each wait for data. A provider that sets `first_event_timeout_ms` gives its headers and first streamed event a shared deadline instead, counted from when the request went out; keepalive comments do not move it, and `timeout_ms` bounds the waits after the first event. Only Antigravity sets one: 300 s for both, as oh-my-pi allows Cloud Code Assist, because argon streams no thought parts, so its thinking is a silent socket. Everyone else keeps one per-wait budget (60 s for the OpenAI clients, 120 s for Claude, Bedrock, Vertex). `ALBEDO_PROVIDER_TIMEOUT_MS` holds every budget to at most that many ms, so tests can reach a timeout in seconds.

Connections are kept alive. When an exchange returns `Ok`, its connection goes to `albedo_openai_pool`, one process started on first use, which reads whatever the exchange left unread (a stream ends at its terminal event, often before the chunked terminator; at most 64 KiB within 5 s) and then keeps it idle for the next request to the same scheme, host, and port: up to 60 s, at most 8 per host, newest reused first. A request that arrives while the only connections to its host are still reading that rest waits up to 50 ms for one instead of opening its own. A failed or cancelled exchange closes its socket, so the server stops generating. HTTP/1.0 responses, `connection: close`, and close-delimited bodies are never kept, and an idle connection that closes or sends anything is dropped. A request whose pooled connection fails to send, or closes before any response byte, goes out once more on a new connection; any later failure is a transport failure for the retries above. Reuse saves the TCP and TLS handshakes, about 45 ms per request to `api.openai.com` from a nearby network.

A request's timeout (60 s for model providers) bounds connecting and the wait for the response headers. After them, a stream may stay silent for as long as the server takes: some chat-completions servers, z.ai's among them, send a whole tool call in one chunk once it is generated, so writing a large file is silent for minutes. The client then waits on the connection rather than on data. Its sockets use TCP keepalive that starts probing after the same timeout of silence and closes the socket when four probes a quarter of that apart go unanswered, so a dead server still fails the request, as a closed connection the turn retries; cancelling a turn stops the wait at once.

## Chat completion finish trailers

The chat reducer accepts a choice repeating the same finish reason before
`[DONE]` when its delta carries no data, including OpenRouter's usage-bearing
trailer, which repeats `role: "assistant"` with `content: ""`. A role and empty
strings are not data. The trailer's usage is retained; a different or missing
finish reason, or any text, refusal, reasoning, or tool call, still fails with
`chat choice after finish reason`.

## decode diagnostics

Claude and Antigravity event and replay decoding preserve JSON error categories or expected types and field paths. Diagnostics omit raw provider values and unexpected JSON bytes or sequences.

## Clock sources

`albedo/clock` distinguishes wall timestamps from monotonic deadlines; shared-helper rules live in [runtime](runtime.md#clocks). Request records, quota reset times, and persisted expiry values use system time. Session, family, deletion, and transport deadlines use monotonic time rather than durable timestamps. Codex model-cache freshness retains its OS-clock source through `os_system_ms`.

SSE framing keeps native binary search (a single-byte search each for LF and CR), sub-binary compaction, and native UTF-8 validation of each completed line; `bit_array.to_string` would walk one codepoint per call. Gleam owns field splitting and uses a line that arrived whole without copying it. The events most of a stream is (Responses text, reasoning, and argument deltas; a chat chunk of text, reasoning text, or tool call fragments; Claude's content block deltas; a Vertex or Cloud Code Assist chunk of text and thought parts) are read with the field readers in `openai_api/fields.gleam` instead of `gleam/dynamic/decode`, which re-validates every string and builds field paths even on success; any other shape falls back to the decoder, which owns error messages. Avoid two-byte `binary:match` patterns and `string:trim` on hot paths: both compile a pattern per call. `gleam run -m manual/stream_benchmark` times framing, reduction, and request encoding offline; `gleam run -m manual/stream_rate_benchmark` streams Responses, Chat Completions, Claude, Vertex, and Cloud Code Assist from `test/manual/mock_openai_server.py` through the real transport and reducers, optionally with tool-call arguments and several streams at once, and reports CPU, reductions, and latency per token.

Session-name generation is recorded as `kind=title`. It shares the ordinary request accounting and authorization path, but does not retry transient transport failures. Completion refreshes session spend even after the main turn ends. Cancellation allows the transport to finish recording observed usage before the worker is terminated. As with other requests, a hard process or daemon crash can prevent recording final provider usage.

## Side inference

Request kind `side` records one side-question attempt with a null transcript
seq. It contributes to session spend and hourly usage, but does not replace the
last turn, cache-warming prefix, latest usage or context snapshot. The request
is non-patient and has no transport retry. Cancelling allows the transport two
seconds to record observed usage before terminating its helper.
