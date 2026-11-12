# Provider requests

The daemon records provider attempts separately from the conversation
transcript. [`requests.gleam`](../src/albedo/daemon/requests.gleam) owns the row
schema, prefix identity, recording, and queries. These records support usage and
cache analysis. They do not store request bodies.

## What a row holds

A row identifies the session, request kind, profile, provider, account when
known, model, timing, outcome, and optional status and error. It can also
contain reported usage, cost, stream observations, and response identifiers.
Kinds include turn, summarizer, background, title, and side calls. `outcome`
bounds HTTP and provider error details to 2,000 text scalars before adding a
truncation marker. See
[`Call`, `outcome`, and `record`](../src/albedo/daemon/requests.gleam).

`record` returns a result, so a storage failure can prevent a row from being
recorded. A row starts with a null transcript sequence. `attach_in` can attach
it after the transcript row commits. Reported cost contributes to session spend
in the same store operation as the insert. Missing cost adds nothing.

## Prefix identity

[`prefix`](../src/albedo/daemon/requests.gleam) hashes the instructions and tool
definitions as the request head. It records the projected input count and, when
projection replaces history, the count replaced and a hash of the replacement.
`direct_prefix` describes calls outside session projection without a replacement
identity. These hashes help compare requests without storing their bodies. They
do not prove a provider cache hit.

## Reading requests and usage

[`page`](../src/albedo/daemon/requests.gleam) reads session rows with an ID
cursor and time filter. The
[session HTTP handler](../src/albedo/daemon/http_sessions.gleam) exposes the
request listing. The
[usage-hours migration](../src/albedo/daemon/migrations/usage_hours.gleam)
defines an insert trigger that aggregates calls, errors, and token counts by
hour, profile, provider, account, model, and kind. See [quota](quota.md) for
separately polled provider readings.

## Usage totals

[`usage_hours.summary`](../src/albedo/daemon/usage_hours.gleam) reads hourly
aggregates into day totals and per-profile, provider, account, and model
summaries. It reports when its model or account lists are truncated. Day totals
include all matching aggregate rows, including rows omitted from those lists.
These are totals of recorded usage, not an independent measurement of provider
billing.

## Image generation

The [Codex image driver](../src/albedo/harness/extensions/codex/imagegen.gleam)
does not record its calls through `requests.record`. Image generation is
therefore absent from these request listings, recorded spend, and usage totals.
Missing image usage does not establish that a call consumed no quota or incurred
no charge. See [image generation](imagegen.md) for request identifiers and
recovery rules.

## Transport

[`openai_api`](../src/albedo/openai_api.gleam) validates client header values
before transport. [`stream_http`](../src/albedo/openai_api/stream_http.gleam)
handles streaming exchanges, and
[`transport`](../src/albedo/openai_api/transport.gleam) exposes both ordinary
receive and deadline-based receive functions. Do not assume every stream wait
has a timeout.

The [connection coordinator](../src/albedo/openai_api/connect.gleam) tries IPv4
and IPv6 concurrently for hostnames. HTTPS selects the first connection that
completes certificate verification, so a failed or stalled TLS handshake on one
family does not discard a usable connection on the other. IP literals use only
their own address family.

The [streaming transport](../src/albedo/openai_api/albedo_openai_transport.erl)
builds TLS options and loads trusted certificates only for HTTPS connections.
Plain HTTP connections do not need that initialization.

One monotonic deadline covers fresh connection establishment, including DNS,
TCP, TLS, and socket handoff. Cleanup confirms that losing attempts have stopped
before returning. Cleanup can finish after that deadline while workers are being
stopped. This budget does not replace the separate send, first-event, or
response-body budgets.

Keep socket ownership and process cleanup in the
[native adapter](../src/albedo/openai_api/albedo_connect.erl), and connection
selection policy in the coordinator. Attempts must not send HTTP requests. Only
the selected connection reaches the existing request guard and HTTP writer.
Preserve certificate and hostname verification, pool ownership, and the rule
that guarded requests never replay implicitly when changing this path.

## Mistral wire projection

The [Mistral wire module](../src/albedo/harness/extensions/mistral/wire.gleam)
normalizes streamed thinking parts, projects replay for the current reasoning
effort, and maps tool IDs before using the shared Chat Completions codec. It
leaves stored replay unchanged. The
[sign-in module](../src/albedo/harness/extensions/mistral/sign_in.gleam) builds
the browser sign-in's requests and PKCE pair, checks that returned URLs stay
under the console, and builds the stored key account. The
[native sign-in module](../src/albedo/harness/extensions/mistral/albedo_mistral.erl)
sends the requests and runs the status poll, which a person's input interrupts.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Models catalog](models.md)
- [Quota](quota.md)
