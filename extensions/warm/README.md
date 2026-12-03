# albedo_ext_warm

`albedo_ext_warm` repeats an idle session's last provider request while the
session awaits child sessions or background jobs so the provider's prompt cache
stays warm. The `warm` extension is enabled by default, has no extension
dependencies, and declares no capabilities or tables. Warming spends provider
usage and does not guarantee a cache hit.

- [`extension`](src/albedo_ext_warm.gleam) exports `extension()`.
- [`extension.gleam`](src/albedo_ext_warm/extension.gleam) registers the `warm`
  settings section and an `OwnedManagedPlugin` worker whose cleanup stops with
  the runtime.

## Eligibility and settings

`wanted` queries `Session.awaited()` for live work that can wake the session.
Warming also requires a matching TTL and at least `warm.minCachedTokens`
(default `1024`) of cached input plus cache-creation tokens on the captured
call.

- Budgeted thinking cannot be warmed because Anthropic requires the thinking
  budget below `max_tokens` (so a 1-token ping fails, and dropping thinking
  breaks the prefix). `anthropic-api` refuses such a ping before sending, ending
  warming for that idle stretch. Adaptive thinking has no budget and warms
  normally.
- Explicit cache marks supply their shortest TTL. Otherwise, the first clock
  tier of a matching `Refresh` or `Fixed` entry in the
  [cache TTL table](../../robot-docs/cache-ttl.md) supplies the TTL (see
  [model facts](../../robot-docs/model-facts.md)).

## Scheduling and stopping

`step` and `due` manage the worker state machine:

- `CallSent` replaces the captured call and resets the ping count.
- Uncancelled `TurnEnded` schedules a ping if eligible, `Stirred` invalidates
  older ticks, and `Compacted` clears the call.
- A restored call schedules a ping only when the worker has no call yet. Both
  paths re-check `Session.awaited()` when the tick fires.
- For TTLs over 10 seconds, the interval is `min(90% * TTL, TTL - 10s)`. Shorter
  TTLs use `90%`. The timer runs from the request start or response finish
  specified by the TTL entry for the last prefix send.
- The ping cap is `max(0, floor(write / read) - 1)` using default multipliers of
  `1.0` (write) and `0.1` (read) when absent. A failed call or a ping reporting
  zero cached input after a cached original call stops the sequence.

## Background requests and restoration

`ping` clones the captured request with `patient = False` and
`max_output_tokens = 1` (Chat Completions) or `16` (Responses), preserving its
prefix identity through `Session.call`.

After a daemon restart,
[`session_last_call.gleam`](../../apps/albedo/src/albedo/session/session_last_call.gleam)
rebuilds a candidate request and checks its prefix identity before restoration
so a changed request does not warm a stale prefix.

## Related pages

- [Prompt cache TTL table](../../robot-docs/cache-ttl.md)
- [Provider requests](../../robot-docs/provider-requests.md)
- [Durable operation admission](../../robot-docs/operations.md)
- [All robot docs](../../robot-docs/README.md)
