# albedo_ext_warm

This package ships two alternative cache policies. Select one in `/extensions`
for the session or as a global default. Selecting `idle-compact` replaces `warm`
without changing the compaction strategy. When switching policies, the
[web](../../web/src/lib/settings/extensionChoice.ts) and
[terminal](../../cli/internal/tui/screens/settings/extensions/picker.go)
confirmations name the policy you’ll turn off. Disable both to let the cache
expire without a request.

## Idle compaction

[`idle-compact`](src/albedo_ext_warm/idle.gleam) is off by default. After a
successful turn it schedules one forced fold using the session's current
[compaction strategy](../../robot-docs/compaction.md). The last call must have a
known TTL and at least `idle-compact.minCachedTokens` tokens read from or
written to cache (default `100000`, range `1` to `10000000`). The setting is
checked again when the timer fires. This does not change `/compact-at`.

The timer uses the same clock as `warm` but aims for 85% of the TTL or the warm
interval below, whichever comes first. That is 4 minutes 15 seconds for a
five-minute TTL and 51 minutes for an hour. It discards ticks at or past 90%,
when [the model loop](../../apps/albedo/src/albedo/agent/model_loop/loop.gleam)
stops offering cached replay. A timer never repeats a fold on its own. Changing
the session, starting a new turn or disabling the extension invalidates the
timer. A daemon restart does not restore it.

[The session actor](../../apps/albedo/src/albedo/session/turns/session_worker.gleam)
checks the call and the deadline again. Active turns and waiting input take
precedence. A background job or child need not have finished. If its result or a
new message arrives after admission, it waits as during `/compact`. The fold
does not start a Python kernel. Mesh-protected sessions, ACP sessions and
external-agent sessions do not participate.

A fold can spend provider usage even if you never return. A provider can evict
the prefix early, and a strategy may make separate summary requests. Neither a
cache hit nor a smaller next bill is guaranteed. The original transcript stays
in storage, but the model may lose details in a summary.

## Cache warming

`warm` repeats an idle session's last provider request while the session awaits
child sessions or background jobs so the provider's prompt cache stays warm. The
`warm` extension is enabled by default, has no extension dependencies, and
declares no capabilities or tables. Warming spends provider usage and does not
guarantee a cache hit.

- [`extension`](src/albedo_ext_warm.gleam) exports `extension()` and
  `idle_compact()`.
- [`extension.gleam`](src/albedo_ext_warm/extension.gleam) registers the `warm`
  settings section and an `OwnedManagedPlugin` worker whose cleanup stops with
  the runtime.

## Eligibility and settings

`wanted` queries `Session.awaited()` for live work that can wake the session.
Warming also requires a matching TTL and at least `warm.minCachedTokens`
(default `1024`) of cached input plus cache-creation tokens on the captured
call.

- Explicit cache marks supply their shortest TTL. Otherwise, the first clock
  tier of a matching `Refresh` or `Fixed` entry in the
  [cache TTL table](../../robot-docs/cache-ttl.md) supplies the TTL (see
  [model facts](../../robot-docs/model-facts.md)).

A session whose turns an [external agent](../../robot-docs/acp-client.md) runs
is never warmed. Its turns send no request of Albedo's, so no call is captured,
and the session refuses a background call, which ends a ping left over from an
earlier profile.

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

`ping` clones the captured request with `patient = False` and preserves its
prefix identity through `Session.call`. It sets an output cap of 16 for
Responses and 1 for Chat Completions. Claude on Chat Completions gets 5024
tokens so the request can carry the minimum 1024 thinking tokens and 4000 tokens
reserved for output.

After a daemon restart,
[`session_last_call.gleam`](../../apps/albedo/src/albedo/session/history/session_last_call.gleam)
rebuilds a candidate request and checks its prefix identity before restoration
so a changed request does not warm a stale prefix.

## Related pages

- [Prompt cache TTL table](../../robot-docs/cache-ttl.md)
- [Provider requests](../../robot-docs/provider-requests.md)
- [Durable operation admission](../../robot-docs/operations.md)
- [All robot docs](../../robot-docs/README.md)
