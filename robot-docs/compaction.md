# Compaction

Compaction changes the conversation projected into a model request. The durable
transcript remains the source for text history, but tool-output image payloads
can be elided. The strategy interface and request preparation live in
[`compaction.gleam`](../packages/albedo_sdk/src/albedo_sdk/compaction.gleam).
The [context inspector](context.md) reports the prepared request and its
compaction observation.

Explicit HTTP compactions use
[durable receipts](operations.md#compaction-receipts). Connection loss does not
cancel accepted work. The receipt preserves a failed result after a strategy was
applied, and interrupted receipts require inspection before new work.

## Request preparation

A `Strategy` supplies `project` and `compact`. Projection reads saved strategy
state without writing it or calling a model.
[`prepare`](../packages/albedo_sdk/src/albedo_sdk/compaction.gleam) projects the
history, applies notes layers, and compacts when the strategy says the
projection is due or the request forces compaction. It compacts at most once per
request, then projects again. Errors propagate to the caller.

[`triggered`](../packages/albedo_sdk/src/albedo_sdk/compaction.gleam) triggers a
forced compaction regardless of capacity. Otherwise it compares the request's
size with a percentage of known capacity. Without capacity it does not trigger
automatically.

Every strategy sizes through `Context.sizing` (`compaction.Sizing`), rather than
turning lengths into tokens itself. A request's size is the provider's count
when its route has a count endpoint (`Upstream.count`), else the reported input
and output of the request it continues plus an estimate of what came after, else
an estimate of the whole request.
[`measured`](../apps/albedo/src/albedo/model_loop/measured.gleam) owns that
rule: what a reply's usage measured (how many inputs its request carried and
their input chain, nothing when the reply reported no usage), and that a request
continues it only while it starts with the same inputs.
[The loop](../apps/albedo/src/albedo/model_loop/loop.gleam) keeps the value
between steps and rebuilds it from the request ledger after a restart. Rows are
priced by their source session and sequence from the reported usage of the calls
that wrote and first sent them (`requests.row_costs`). Inputs without a known
source use estimates, including synthesized inputs with the same content as a
transcript row and one-to-many provider projections. The
[link lookup](../apps/albedo/src/albedo/storage/requests/sql/linked_rows.sql)
reads the requested rows once and then finds the other transcript rows that
share their provider requests.
[`size`](../packages/albedo_model/src/albedo_model/size.gleam) is the one module
that estimates: a crude length measure, with clips priced by their route
(`size.Route.clips`, see [media](media.md)), times a correction each response
teaches for its route and model, priced high until a route has reported three
times and held within one to four times the crude measure. Each observation's
`size` says how much of it was counted, reported or estimated, with the
correction the estimate used (see [the context inspector](context.md)).

Each strategy's observation names where it compacts as `trigger_tokens`, in the
same measure as the observation size's `tokens`. For `rolling`, `snapcompact`
and `coding-lcm` it is their share of the window rounded up to a whole token,
the boundary
[`triggered`](../packages/albedo_sdk/src/albedo_sdk/compaction.gleam) compares
against. For `persistent-agent` it is `foldTokens`, or 85% of a smaller window.
The full and summary context views both carry it, and it is null until a request
has been observed. The context meter draws compaction at that point and counts
the tokens left until it, and draws neither when the strategy reports none.
Clients must not derive the point from the window themselves.

`persistent-agent` and `coding-lcm` size their tails, chunk checks, pressure
relief and merge guards the same way. `persistent-agent` starts a fold only on
the trusted part of a request's size: what providers measured, and estimates
once their correction has settled from reported usage. A request sized only by a
provisional estimate, such as the first after an upgrade, never folds, and its
observation says so. A request that still overflows comes back as a
`ContextTooLong` refusal, and
[`loop`](../apps/albedo/src/albedo/model_loop/loop.gleam) forces one compaction
and resends it. The refusal covers a body past the provider's byte limit as well
as a prompt past the window: Google's
`The message size (N bytes) exceeds 30.000MB limit.` (Claude via Antigravity),
Gemini's
`The input token count exceeds the maximum number of tokens allowed N.`,
Anthropic's `request_too_large`, and Anthropic's 400 `invalid_request_error`
(`prompt is too long: ...`) read as `ContextTooLong`, since a session of
screenshots reaches those limits long before its window. That compaction never
replays the refused request to summarize it, since the summary would be refused
the same.

## Row sizing in extensions

Use `context.sizing.rows(rows)` when each `compaction.Row` carries the origin of
the occurrence it represents. Use
`compaction.size_inputs(context.sizing, inputs)` for bare inputs, including
summaries and notes created by the strategy. This replaces
`context.sizing.inputs(inputs)`.

A stored-fold provider returns `compaction.Prior(folds, rest, rest_offset)`. Set
`rest_offset` to `Some(list.length(evicted))` if the provider removes `evicted`
and returns the untouched suffix. Use `None` if the provider rewrites or
reorders that history. Use `compaction.no_prior(history)` when it applies no
folds. A strategy can get that suffix's sourced rows from
`compaction.prior_rows(context.sizing, prior)`.

The `compaction.Project` callback receives `transcript.SourcedEntry` values and
returns `compaction.Row` values. Preserve a source when one projected input
represents the source occurrence. Give a merged or split input `None` for its
source when one occurrence cannot price it.

## Strategies

The `/compact` command retains the active strategy or switches to `snapcompact`,
`rolling`, `coding-lcm`, or `persistent-agent` on an idle session while keeping
the durable transcript intact ([commands](../extensions/commands/README.md)).

- [`snapcompact`](../extensions/snapcompact/README.md): compacts older history
  as rendered image frames or serialized text with a verbatim tail. It inspects
  the request's `ImageLimits` (`VisionProfile`, forced to no images by
  `runtime.upstream` for text-only models) and delegates text-only fallbacks to
  `rolling`'s strategy and storage handle. Its companion `snapcompact-memory`
  owns the archive tables, `transcript.grep`/`transcript.read`, cleanup, and
  rewind following.
- [`rolling`](../extensions/rolling/README.md)
  ([`albedo_rolling`](../packages/albedo_rolling/README.md)): maintains an
  incremental summary keyed by user-message fingerprints and clears stale state
  on transcript rewind.
- [`coding-lcm`](../extensions/lcm/README.md)
  ([`albedo_lcm`](../packages/albedo_lcm/README.md)): maintains a hierarchical
  DAG summary graph owned by `lcm-memory` (`FollowPlugin` handles forks and
  rewinds across strategy switches, and `uncovered_of` preserves the prefix
  tail).
- [`persistent-agent`](../extensions/persistent_agent/README.md): forms dated
  first-person memories and consolidates older levels over the shared LCM graph
  when total memory exceeds `memoryTokens`, recording 24-hour failed-merge
  backoffs locally.

See [shared library tables](extensions.md#shared-library-tables) for how
strategies share `rolling` and `lcm-memory` storage handles.

## Persona compaction instructions

A [prompt value](prompts.md) can carry a `compaction` policy separately from its
main instructions. A [persona library entry](../extensions/personas/README.md)
is one source of this value. `augment` adds the policy's instructions to the
strategy's task. `replace_system` uses them as the summarizer's complete system
prompt and sends the strategy's task in a separate input. The session pins the
resolved policy. Source-file or catalog edits do not change it. An explicit
prompt change affects later compactions, not saved summaries. A compaction-only
value leaves main instruction loading unchanged.

The policy applies to history summaries and summary merges. Notes rewriting and
abandoned-branch summaries keep their own instructions. Snapcompact's frame
archive does not call a summarizer, so the policy affects only its text
fallback.

A system replacement uses a standalone request. It does not replay the main
conversation's cached prompt, so it can cost more than a cached compaction. The
strategy still selects the source history, sets output limits, checks replies,
and commits saved state. A custom prompt does not grant tool execution.

[`SummaryRequest.purpose`](../packages/albedo_sdk/src/albedo_sdk/compaction.gleam)
keeps these jobs separate.
[`model_loop.summarize`](../apps/albedo/src/albedo/model_loop/loop.gleam)
applies the pinned policy. Strategies retain ownership of their task
instructions.

## Summary failures and progress

[`reply_text`](../packages/albedo_sdk/src/albedo_sdk/compaction.gleam) rejects
an empty summarizer reply and detects replies that stopped before finishing. A
long reply cut at its output limit is kept as a `Summary` with `cut_off` set,
and its text ends with a closing note for the reader. Code decides on the flag,
never on the note. A summary combined from parts is `cut_off` when any part was,
even when the reply that combined them finished. `persistent-agent` discards a
consolidation merge marked `cut_off`, because the merge lost its end and would
replace complete memories. LCM graph nodes and pending memories store the flag
in a `cut_off` column, and a forced `persistent-agent` fold re-forms any cut-off
leaf from its rows. Nodes written before that column were marked once, when it
was added, by whether their text ends with the note.

A `Summary` also names the provider request whose reply is its text, in
`written_by`: the `provider_requests` row the loop recorded for the call, or the
call that joined a summary's parts. Text kept verbatim has none. Graph nodes and
pending memories store it in a `written_by` column, so what a memory cost to
write is read from that call's reported usage rather than from its text. Nodes
written before the column stay unlinked, and nothing guesses a link for them. A
transfer shifts the column with the requests it moves.

Compaction exposes progress stages and updates through `ProgressUpdate`.
Consumers must handle failure as well as progress. A compacted request is a
projection, not a replacement for the durable transcript.

The [notes layer](../extensions/notes/README.md) rewrites notes when newly
evicted history extends beyond its saved cut. Summarizer failures keep the prior
notes and add a failure observation. Configuration, storage reads, or saving
updated notes can still fail preparation after the strategy commits.

## Image retention

[`images.elide_evicted`](../apps/albedo/src/albedo/storage/images.gleam) can
replace evicted tool-output images with a marker while retaining their text. A
fit row scaled from a picture no row of the session shows any more becomes its
note. Unreferenced payloads, scaled copies included, are then released. User
uploads are excluded from that cleanup. The same module implements age-based
tool-image expiry, and runs the payload reads and inserts that
[`sdk/images`](../packages/albedo_sdk/src/albedo_sdk/images.gleam) exposes
([core table operations](extensions.md#core-table-operations)). A transcript row
or a saved summary does not guarantee continued access to an image payload.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Context inspector](context.md)
- [Extensions](extensions.md)
- [Media input](media.md)
- [Python kernel state](kernel-state.md)
- [Plugins](plugins.md)
