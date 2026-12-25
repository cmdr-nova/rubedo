# Release operation lifetimes

This is an opt-in, daemon-local barrier, not a proof that the entire machine or
a remote service is quiescent. It is independent of transport and scheduler
admission so already admitted work can finish before the last gate closes.

Provision two distinct absolute paths, in trusted directories, before starting
the daemon:

- `ALBEDO_RELEASE_OPERATIONS_FILE`: a regular file whose only valid contents are
  `open\n` or `closed\n`. The release controller should publish changes
  atomically.
- `ALBEDO_RELEASE_OPERATIONS_STATE_FILE`: an existing private regular file
  (0600, one link, writable by the daemon), initialized to `clean\n` **only**
  after an operator has verified that no previous effects remain.

Do not replace or truncate the journal while the daemon is running. Before a
lease is granted, the owner synchronously records `active-or-uncertain\n` in the
journal. Only the last confirmed completion may return it to clean. Unexpected
owner death, ambiguous errors, journal failure, or an interrupted daemon leave a
sticky uncertainty latch. Ordinary work can continue when admission is open and
the journal is valid, but a release cannot clear the latch. There is
intentionally no automatic reset. Missing or invalid files deny new work when
the feature is configured.

Close upstream admission and pause dispatch first, allow already admitted turns
and kernel work to finish, then close the operation marker. A live lease can
admit descendants while closed; the parent and children have independent
lifetimes. Observe the authenticated release status after closing the marker.
Only `operations.tracked_drained` means this tracked subset is drained; an
unavailable observer or dirty journal never counts as clearance.

The SDK tool invocation, kernel host calls through durable reply recording,
finite MCP calls, image-generation request workers, routed extension calls, and
Honcho delivery attempts use the lease. An extension with independently
scheduled work must use explicit `spawn_tracked` or `acquire` / `finish` and
must not report completion until it owns a terminal outcome. A successful local
response cannot certify remote descendants or remote asynchronous jobs. An error
is treated conservatively as potentially effectful even if some specific errors
could be classified as harmless later.

Held MCP streams, queued or retryable work not currently running, arbitrary
extension processes, detached external jobs, and uninstrumented remote provider
workers require independent inventory and terminal evidence. The status
therefore always reports incomplete extension coverage and leaves
`quiescence_proven` false. Never use this subset as authority to restart.

The `extension_queues` status adds a read-only Honcho observation via a typed
host-only peer callback. It reports recovery, running work, queued wakes, dirty
keys, retry timers and durable backlog counts, including attempted jobs, blocked
bindings, clone requests and pending backfill. The actor and SQLite observations
are not atomic. Missing, starting, quarantined or timed-out observers never
imply an empty queue. Transcript capture gaps, unknown external effects and
uninstrumented extensions remain outside the observed subset. Both queue
coverage and overall quiescence remain incomplete. New publishers can register a
queue observer through the scoped peer registry, and the host must explicitly
add them to the inventory before relying on their evidence.
