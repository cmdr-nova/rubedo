# Context inspector

The context inspector describes a prepared model request.
[`context_snapshot.from_request`](../apps/albedo/src/albedo/observation/context_snapshot.gleam)
builds sections for present instructions, conversation history, and encoded tool
schemas. The snapshot identifies the provider, model, protocol, and available
compaction observation. See [compaction](compaction.md) for how a strategy
prepares the conversation.

## Request composition

The instructions section contains the request instructions. The history section
represents the prepared inputs, and the tools section uses the provider's tool
encoding. Section metadata includes item and byte counts. History inspection
renders user text, assistant text, and tool output, but replaces images with
metadata and opaque provider replay items with a marker. The inspector does not
expose those payloads. See
[`inspection_entry` and `input_omission`](../apps/albedo/src/albedo/observation/context_snapshot.gleam).

A snapshot can be pending before a request has been prepared. A ready snapshot
has an identity, section previews, and compaction information. Usage metadata
can update the snapshot.
[`session_run.gleam`](../apps/albedo/src/albedo/session/session_run.gleam)
captures the prepared request, and
[`session.gleam`](../apps/albedo/src/albedo/session.gleam) reads and can rebuild
the snapshot.

The compaction information carries the request's `size`, a
[`size.Total`](../packages/albedo_model/src/albedo_model/size.gleam) reported by
the strategy, or `null` while the strategy has none. When present, `size` is an
object containing `tokens`, the `measured` part with its source
(`count_endpoint` or `reported_usage`), and the `estimated` part with its
correction. Clients show each part for what it is and label the estimate,
without reconstructing how a count was derived from text.

A ready summary's `media_tokens` gives the tokens used by the request's
pictures, audio, and video by kind, priced on the request's route with
[`size.image_tokens`](../packages/albedo_model/src/albedo_model/size.gleam). The
pricer prices pictures by tiles and clips by how long they play where the wire
publishes a rate (see [media](media.md#formats-and-limits)), before applying any
correction. Only media carried by the request counts, so clips a compaction
summarized or a model does not read are left out.

A client cannot price a clip itself because it does not know how long the clip
plays. The web context meter therefore weighs its images, audio, and video
slices using these numbers, falling back to its own estimate from the history
only for a daemon that omits them.

## Sessions an agent runs

A session on an [agent profile](acp-client.md#usage-and-context) sends no
request of Albedo's. Its snapshot holds what a new agent conversation would be
handed: the instructions, the python tool, and the history as the compaction
strategy shows it. The compaction `size` is the agent's own report of what its
conversation holds, once it has made one, shown as measured from reported usage.
The agent's conversation itself is not readable from the daemon.

## Selected prompts

A session uses the resolved [prompt value](prompts.md) captured at creation or
its latest explicit prompt change. It does not resolve a catalog ID or read
source paths again. The main instructions compose with the core harness, enabled
extension and tool instructions, and workspace conventions. Assistant display
identity is separate configuration. Neither a prompt source label nor a filename
becomes an identity instruction automatically.

A value with main `system` text replaces the customizable legacy prompt path and
the default coding-agent base line: the session's system prompt starts with that
text. That session does not load `SYSTEM.md` or `APPEND_SYSTEM.md`. A
compaction-only value, an identity-only change, or no prompt override keeps
normal legacy loading and source invalidation. Clearing the main override
restores that path.

Snapshots survive restarts, forks, rewind archives, and transfer without a
catalog or source files at the destination. Compaction changes conversation
history, not the pinned main instructions. An idle prompt change rebuilds the
composition and releases the old prompt pin for the next request. Stored legacy
persona snapshots retain their former effective identity instructions and
historical assistant labels.

## Companion federation activity

The optional [`federated_activity.py`](../scripts/federated_activity.py) adapter
projects a bounded history of confirmed conversation days from the companion's
existing persistent federation ledgers. It opens the ledger read-only and
selects aggregate metadata, not transcript text. Private peer activity requires
both a received and a sent turn on the same day. Guest activity requires the
exact owner-selected identity, target companion and topic in the existing
friendship ledger. Duplicate turns on one day count once. The windows are 90
days for private peers and 30 days for guests, or the source retention if it is
shorter. No additional inference, memory database or background task is needed.

The trusted owner-side caller supplies at most eight exact scopes and local
display labels. It must recheck its own authorization and revocation policy
before calling, use only trusted local labels, and omit the projection on read
failure. Use the rendered dates and counts only as data in an authenticated
private owner conversation. Do not attach them to a shared persona, public
posting prompt, guest session, or credentialed tool instruction. The adapter
neither grants access nor routes messages, and is not automatically wired into
the daemon; the companion's private owner-chat integration is separate.

### Private companion history and approved summaries

The opt-in helper [`companion_context.py`](../scripts/companion_context.py)
partitions state and history paths by authenticated audience, lane, actual
provider and text-only versus tool-enabled mode. Never migrate unclassified
history into a remote-provider or public scope. The host adapter must select
paths before reading any history, earlier context or quoted replies, and must
repeat that selection after provider fallback. Omit unclassified quotes and
earlier context. Private activity and approved summaries are available only for
authenticated owner-local text-only turns.

The owner-side adapter may persist individually confirmed, bounded,
owner-authored summaries using the private owner-only approval directory. No
transcript is copied and no model is called. Records are content-addressed and
checked on read; only currently authorized exact identities and topics are
eligible. Guests cannot approve their own text; the caller must authenticate the
owner before writing and independently recheck revocation before reading. The
helper is deliberately not a network endpoint. The trusted host caller can use
`owner_scope` and `scoped_owner_paths` to resolve the actual provider at each
attempt. Only explicitly authenticated private owner calls may use those paths;
other callers retain their existing per-person storage. Recognized self-hosted
Ollama routes are distinct from Claude and unknown providers. The shell `paths`
subcommand is not an authenticator: it must be run only after the trusted caller
establishes the owner, privacy, lane, actual provider and tool mode. Use private
files (0600) and do not copy legacy files.

The authoritative guest gate can be queried through `active_guest_friends` with
exact owner-configured identities and topics; expired or revoked leases are
omitted. `owner_prompt` assembles the bounded projection only for an
authenticated local text-only turn; callers must check authorization before use
and omit the projection on error. An avatar bridge must authenticate the exact
owner-IM body with a fresh nonce and HMAC before it trusts an owner UUID. A
low-privilege broker may read a root-owned, short-lived metadata snapshot only,
not the raw peer ledger. Federation-bearing responses must not be written to
shared logs, generic memory indexes or public reply caches.

## Local API

The session request handler in
[`http_sessions.gleam`](../apps/albedo/src/albedo/http/http_sessions.gleam)
serves the summary at `/sessions/{id}/context` and sections at
`/sessions/{id}/context/{snapshot_id}/sections/{section_id}?page=0`. A section
request requires its captured snapshot identity and a page. A changed snapshot
returns HTTP 410 with `context_changed`. An unknown section or page returns HTTP
404 with `context_section_unknown`. Request-list pagination parameters are
rejected for these resources.

[`context_snapshot.page`](../apps/albedo/src/albedo/observation/context_snapshot.gleam)
numbers pages from zero and caps each page at 8,000 Unicode scalars. A pending
snapshot cannot provide a page. The terminal inspector consumes this interface
in [`inspector.go`](../cli/internal/tui/screens/inspect/context/inspector.go).

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Compaction](compaction.md)
- [Audio and video input](media.md)
- [Provider requests](provider-requests.md)
- [Web client](web.md)
