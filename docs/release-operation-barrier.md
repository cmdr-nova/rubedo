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
imply an empty queue. Unknown external effects and uninstrumented extensions
remain outside the observed subset. Both queue coverage and overall quiescence
remain incomplete. New publishers can register a queue observer through the
scoped peer registry, and the host must explicitly add them to the inventory
before relying on their evidence.

The Honcho observer now compares each persisted cursor with the corresponding
core transcript upper sequence in the same SQLite snapshot. Uncaptured tail and
backfill bindings and cursors ahead of the transcript are counted, not
transcript content. The same query also observes the earliest retained rewrite
sequence from the core journal. A rewrite at or before a persisted cursor counts
one rewrite-evidence binding, including when the upper sequence is unchanged.
This is historical evidence, not a replay obligation or proof of remote
correction. Photon reports pending reads, durable outbox, unconfirmed reply/send
reservations and live helper/sender flags. MCP reports pending event batches,
due polls, pauses and gaps, event worker/network-lease counts and durable
channel/resource subscriptions for configured and editor servers. Schedule
reports due and future occurrences separately; future jobs are not an active
delivery. A durable-only or partial observer does not invent zero runtime
activity. Webhook intake uses core mail; its credential sweeper, other extension
actors and remote work remain unobserved. No observed counter authorizes
promotion.

MCP pending-batch counts are subscription rows, not individual occurrences.
Honcho capture-gap counts are enrolled bindings, not transcript row counts.
Observers are individually bounded; an unavailable observer cannot be treated as
a zero count even if its neighbours return observations.

The MCP channel and resource managers publish independent host-only observations
including active and stopping workers, network leases and waiters, worker
mailbox message counts (including control messages), unreadable mailboxes, and
reported local buffer counts. Channel delivery reports one item while a post is
in flight; resource workers report distinct coalesced URIs and dropped updates
since their last flush. The buffer reports and process mailbox samples are
non-atomic, can lag ingress, and cannot detect server, transport, or already
discarded data. They are not loss reconciliation or proof of drain. A missing
manager remains unavailable independently of the other MCP managers.
