# Cache management (`warm`)

[Cache management](src/albedo_ext_warm/extension.gleam) is one extension with
one timer per session. Its ID is still `warm`, so existing global defaults,
session overrides and warming thresholds keep working. Enable or disable it in
`/extensions`. Its settings in **Models and caching** apply to every session
where it is enabled. Disable the extension to let the cache expire without
sending a request.

## Idle compaction

`warm.idleCompact` is off by default. Turning it on replaces ongoing cache
warming with one fold before expiry. The fold uses the session's current
[compaction strategy](../../robot-docs/compaction.md), without changing
`/compact-at`. Turning it off disables idle compaction and restores ordinary
warming while awaiting work.

- `warm.minTtlSeconds` (default `600`, range `1` to `31536000`) excludes short
  cache lifetimes. A five-minute cache does not qualify by default.
- `warm.compactMinCachedTokens` (default `100000`, range `1` to `10000000`)
  counts tokens read from or written to cache by the last successful turn call.
- `warm.pingsBeforeCompact` (default `0`, range `0` to `1000`) requests up to
  this many refreshes before folding. Unlike ordinary warming, these pings can
  run **without pending work**. The warming threshold and price cap below can
  reduce the number of pings. A failed or cold ping ends the sequence without
  folding.

For example, set `idleCompact` to `true`, `minTtlSeconds` to `300` and
`pingsBeforeCompact` to `2` for a five-minute cache. If both refreshes are
worthwhile and hit, the manager pings after about 4½ and 9 minutes and asks for
one fold at about 13 minutes 15 seconds. With zero pings it asks at 4 minutes 15
seconds. Each successful ping restarts the cache clock.

An unknown TTL, a below-threshold prefix or a failed or cancelled turn cannot
start this sequence. Activity invalidates the timer. On each notification the
worker rechecks the plan before spending anything. Restarting the daemon does
not restore an idle fold. The
[actor](../../robot-docs/extensions.md#idle-actions) does not wait behind
another turn, queued input or a session transition. Jobs and children may still
be running. A fold does not start a Python kernel.

A fold can spend provider usage even if you never return. A provider can evict
the prefix early, and a strategy may make separate summary requests. Neither a
cache hit nor a smaller next bill is guaranteed. The original transcript stays
in storage, but the model may lose details in a summary.

## Cache warming

With idle compaction off, an idle session repeats its last provider request only
while awaiting child sessions or background jobs that can wake it. The worker
asks `Session.awaited()` when a ping is due, not when scheduling it: a job can
report its start after the turn ends.

## Eligibility and settings

Warming requires a matching TTL and at least `warm.minCachedTokens` tokens
(default `1024`, range `0` to `10000000`) on the captured request.

- Explicit cache marks supply their shortest TTL. Otherwise, the first clock
  tier of a matching `Refresh` or `Fixed` entry in the
  [cache TTL table](../../robot-docs/cache-ttl.md) supplies the TTL (see
  [model facts](../../robot-docs/model-facts.md)).

A session whose turns an [external agent](../../robot-docs/acp-client.md) runs
is never warmed. Its turns send no request of Albedo's, so no call is captured,
and the session refuses a background call, which ends a ping left over from an
earlier profile.

## Scheduling and stopping

Both modes use the same timeline and the SDK's `Session.after_idle`. A ping runs
at the smaller of 90% of the TTL and ten seconds before expiry (90% for TTLs of
ten seconds or less). Its allowance for scheduler jitter is the margin left
before expiry less five seconds, with a two-second floor. A fold aims for 85% or
the ping interval, whichever comes first. It must start before 90%, when
[the host](../../apps/albedo/src/albedo/agent/model_loop/loop.gleam) stops
offering cached replay. The clock starts at the latest send's start or finish,
according to the TTL entry.

The ping cap is `max(0, floor(write / read) - 1)` with default multipliers of
`1.0` (write) and `0.1` (read). A failed call or a ping reporting zero cached
input after a cached original stops the sequence.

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
