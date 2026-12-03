# State, messages, and ownership

## Contents

- Classify the thing being passed
- Choose the consistency boundary
- Build a hybrid deliberately
- Trace lifetime and restart
- Handle work, timeouts, and overload
- Account for cost and target

Treat the recommendations below as design deductions from the source studies,
not universal claims about every Gleam project. Source IDs resolve in
[the source ledger](sources.md). Especially useful precedents include Packages
[S01-S05], Cell [S06-S08], Gloogle [S24-S27], OTP [S09-S12], and Lustre
[S21-S23].

## Classify the thing being passed

Distinguish five cases before proposing an actor or shared store.

**An immutable value.** Pass configuration, parsed requests, a `Dict`, a syntax
tree, or a snapshot as ordinary arguments. Updating a record produces another
value rather than updating the caller's binding. Let a caller explicitly keep
the returned state. Do not invent an actor just to make a record accessible.

**A resource handle.** A database pool, a `Subject`, a socket, or an ETS-backed
cell refers to something with its own behavior. The handle can be immutable
while operations through it cause effects. Read the implementation's concurrency
and lifetime contract. A record containing handles is not a deep immutable
snapshot of their referents.

**Actor-owned evolving state.** Keep the current value in one process and
replace it after each message. Choose this when decisions must be sequenced, the
owner receives asynchronous events, or resources need a common lifecycle. The
ordinary values inside that process do not each need their own process.

**A shared mutable store.** Use ETS or a suitable library when multiple
processes intentionally access one store. Identify the allowed writers and exact
atomic operations. A typed `Cell(State)` does not serialize a sequence of
`read`, computation, and `write`.

**Durable authority.** Use a database or another deliberately durable system
when recovery must retain facts. Neither a process nor ETS becomes durable
because a supervisor restarts it. Distinguish a reconstructible index from
irreplaceable accepted work.

Apply these distinctions to context records. Wisp's example captures a context
in the request-handler closure [S16]. Pog distinguishes a pool reference from a
checked-out connection behind one opaque public type [S19]. The first
observation is not permission to share every possible handle concurrently.

## Choose the consistency boundary

Write the invariant first. Examples include "inventory never falls below zero,"
"one active run per session," and "a reader sees a complete search-index
generation." Then choose an operation that protects the entire invariant.

Do not implement a concurrent increment as:

```text
A reads 10
B reads 10
A writes 11
B writes 11
```

Each store access may be atomic, but the increment is not. Prefer an appropriate
atomic store operation, an explicit compare-and-retry protocol, or one owner
handling `Increment`. For multi-key or durable invariants, use a transaction or
another mechanism whose documented scope covers them. Do not assume
`read_concurrency` or `write_concurrency` options strengthen correctness
guarantees. [E01]

Design actor messages as domain operations when serialization matters. Prefer
`Reserve(quantity, reply_to)` to separate public `GetQuantity` and `SetQuantity`
calls. Two calls are two independently interleavable decisions. Keep ordinary
getters where a snapshot is all the caller needs. Do not ban reads
categorically.

Do not confuse sequential handling with global atomicity. While an actor
performs several ETS writes, direct readers can observe the intermediate store
states. A writer actor serializes its own messages, not arbitrary readers or
other writers.

Use API opacity to restrict which operations ordinary callers can perform. Do
not treat opacity as a security sandbox or a runtime linearity guarantee. In a
BEAM node, public ETS access and FFI can bypass a Gleam wrapper.

## Build a hybrid deliberately

Use **one write coordinator plus direct reads** when reads dominate, writes need
ordering, and the consistency contract permits a published snapshot. Gloogle's
type-search path gives a concrete precedent, where `Add` is an actor message,
while search requests read the cell and traverse an ordinary recursive value
[S24-S26].

For a stricter implementation, use this procedure:

1. Choose the authority, whether actor state, a database, or a recoverable
   source. Call the read-side value a projection when it is not authoritative.
2. Build and validate the next complete snapshot before publishing it. Store
   logically coupled data together when one-object publication matches the
   required invariant.
3. Publish in one documented atomic operation. Do not hide nested independently
   mutable handles inside a purported whole snapshot.
4. Define the acknowledgment point. Reply after publication when success
   promises read-your-write visibility. Otherwise, name the weaker guarantee.
5. Make each logical read capture one snapshot once. Multiple independent reads
   may legitimately observe different generations.
6. Define initialization, unavailable-owner, stale-read, rebuild, and shutdown
   behavior. Test these states explicitly.

Treat protected ETS as a possible enforcement mechanism for owner-only writes
and direct reads. Cell's inspected implementation instead creates **public** ETS
[S07]. Single-writer behavior there is application discipline, not an access
restriction imposed by the library. Do not silently substitute one guarantee for
the other.

Consider publication cost. Replacing one enormous immutable index in a cell on
each small update can copy substantial data. Alternatives include batching, a
granular ETS design with weaker cross-key semantics, or performing queries in
the owner and returning small results. Measure realistic read and write patterns
before choosing.

For multi-table generation swaps, account for reclamation as well as
publication. Swapping a pointer to a new table and immediately deleting the old
table can break readers still using it. Avoid inventing a home-grown reclamation
protocol unless the requirements warrant one. A single-value snapshot or
owner-mediated query may be simpler.

Do not automatically call this architecture event sourcing or CQRS, or add an
event bus. It can be one actor, one small store, and ordinary functions.

## Trace lifetime and restart

For every handle, determine who creates it, who owns the underlying resource,
who may use it, who closes it, and what happens when either party dies.

Creation location matters. Building an ETS table in a parent and passing its ID
to `actor.new` does not transfer ETS ownership. To make the actor the owner,
create the table in that actor's initializer or explicitly transfer ownership
using a supported mechanism. A long-lived parent owning a table is also a valid
design when chosen deliberately. [E01] [S01, S25]

Distinguish three restart problems:

- A PID-backed subject still points at the old process after that process dies.
- A named subject can address a replacement, but sends during absence can still
  fail. It is not a durable queue.
- An old ETS table handle does not become the newly created table just because
  an actor restarts under the same name.

Choose grouped restarts, a stable lookup and indirection boundary, ownership
transfer, or explicit capability refresh to match dependencies. With ordered
dependent children, consider `RestForOne`. Use `OneForAll` for genuinely coupled
groups and `OneForOne` for independent failure. Validate the actual restart
graph, rather than selecting the most reassuring name. OTP's tests assert which
children restart [S11].

Create a finite set of `process.Name` values at application composition time and
pass them down. Do not call `new_name` for every request, dynamic entity, or
repeated child initialization, because its implementation allocates atoms. For
dynamic populations, use an appropriate registry or pass subjects directly. Do
not manufacture a registry when neither is needed. [S12]

Treat connection sessions differently from recoverable services. Glisten's
connection factory uses temporary children [S14]. Replaying a dead socket's old
initialization is not the same as recovering a service. Decide whether a session
should resume, reconnect, fail, or disappear.

## Handle work, timeouts, and overload

Keep a coordinator responsive to the events it must handle. Run long network,
subprocess, or computation jobs in suitable workers when the owner must also
accept cancellation, status, or other sessions' messages. A dedicated worker
that does only one blocking task may correctly block. The rule is not "never
block any process."

Track work identity and completion explicitly. Include a run or request ID, and
where necessary an owner-incarnation token, in result messages. Ignore or
classify stale completions. Do not reset an integer counter on restart and
assume it still distinguishes old work from new work.

Separate domain rejection, dependency failure, and process or transport failure.
A reply type such as `Result(Value, DomainError)` does not make `process.call`
return a timeout as `Error`. The inspected API returns the reply directly and
can panic on transport failure. Check the installed version before selecting a
wrapper. [S12]

Use a reply alias for finite calls when the caller survives a timeout. Gleam
Erlang 1.3.0's `process.call` uses an ordinary subject, so removing its monitor
does not reject late replies. Albedo's 1,000-timeout probe retained 1,000
mailbox entries and 62.5 MiB of reply binaries before alias retirement, and none
afterwards. Retire the alias in a native `after` bracket and flush replies
already delivered before retirement. Test reply and death ordering too.

A timeout means the caller stopped waiting, not necessarily that the operation
stopped. Cancellation also needs a real protocol. Where duplicate external
effects matter, use operation IDs and an idempotency or reconciliation strategy
at the authority. Do not retry a write merely because decoding its result
failed. Pog explicitly performs the query before decoding returned rows. [S19]

Give every queue a policy, such as bounded admission, rejection, batching,
coalescing, pull-based demand, or a justified upper bound. Checking `Busy` only
after processing a message does not bound the mailbox of already queued
requests. Track active workers, queue growth, work age, and rejected and
coalesced work as appropriate. No blanket queue-size threshold is supplied here.

Retain timer identity or generation where obsolete timers can fire. Canceling a
timer can be too late. Schedule the next run after completion for
non-overlapping periodic work, as Packages' periodic worker does [S04]. Choose
fixed-rate scheduling separately when wall-clock cadence matters.

Do not mistake an effect description for an asynchronous execution mechanism.
Lustre separates update logic and effect callbacks, while the executor still
determines execution context [S22-S23]. Keep durable effect delivery separate
too, because returning an effect list does not make the model update and
external side effect atomic.

## Account for cost and target

Bind the fields a callback needs before building a closure stored in ETS or sent
to another process. `fn() { send(state.self, state.changed) }` captures all of
`state`, not just two fields. In albedo's 50-session probe, binding the subject
and message first removed 10.7 MiB from the watcher table and about 49 MiB of
process heaps. Each notification had copied the oversized callback out of ETS.

Prefer compact work inputs and results over sending an entire evolving graph on
every event. Ordinary BEAM message data is copied, with important exceptions for
reference-counted binaries and literals on the same node. ETS object operations
also involve copying. Preserve semantics first, then measure fan-out, copying,
retained snapshots, and mailbox sizes. [E01-E02]

Compact quiet port owners and forwarding relays after frame bursts, not only on
process exit. Albedo's 50-agent probe reclaimed 0.36 to 0.58 MiB per kernel
owner and 0.22 to 0.41 MiB per socket relay with 100 ms quiet hibernation. The
quiet interval determines when to reclaim garbage. A message wakes the process
immediately.

Read-mostly facts that every request asks an actor for belong in a table the
actor publishes while it is open and withdraws before it closes, with the actor
as fallback. Albedo's registry host and live-session lookups went from 19.3 ms
median (8,000 concurrent callers queued on one actor) to under 1 µs. Withdraw
first on shutdown so readers fall back to the actor's refusal instead of reading
a closing owner.

Give long-lived processes a `proc_lib` label so a VM-wide monitor can name them.
A stall line that says `{albedo_session, Id}` is actionable, while one that says
`gleam@otp@actor` is not. A system monitor must be rate-limited and bounded,
because the events it reports arrive exactly when the VM is struggling.

Use `persistent_term` only after establishing that updates are rare and
accepting its update costs. It is optimized for reads, and replacing complex
values can induce VM-wide garbage-collection work. It is not a default store for
changing sessions or per-token state. [E03]

Put changing rate-limit marks and TTL results in lifetime-owned ETS, not
compound persistent terms. In albedo's OTP 29 probe with 8,000 parked processes,
200 account-limit updates took 4.66 ms with persistent-term map replacement and
0.49 ms with ETS. ETS added about 28 ns per lookup. Use a separate entry per
independently updated key. Replacing a whole shared map also loses concurrent
updates. Keep expired-entry cleanup and owner lifetime explicit.

Keep Erlang-specific ownership, ETS, names, and supervision rules out of
JavaScript-only code. Stdlib's private JavaScript dictionary transients show
another approach, using tightly scoped mutation behind an immutable public API
[S29]. That is not shared-memory actor coordination and not a general license to
expose the transients. Preserve encapsulation and test each supported target.

## Pooled single-use resources

The runtime's spare Python kernels
([the kernel doc](../../../../robot-docs/kernel.md), "fresh spare kernels") show
the rules for a pool of resources that a process owns but another process
consumes.

Reserve at the point of use. The owner removes the resource from its ready list
in the same message handler that starts the worker. Checking availability and
taking it in two messages lets two sessions adopt one spare. An availability
read stays advisory. A caller that acts on it must tolerate an empty pool, here
with a cold boot.

Give every asynchronous warmup or cleanup a ticket. A result that arrives after
an invalidation (reload, upgrade, shutdown) is retired through a stop request
instead of entering the pool. A cleanup that fails stays counted against the
cap, so a failing stop cannot trigger unbounded refills.

Gate an action on pool health, not on a ready item, when the action does not
consume the item. In the first design, releasing a kernel waited for a ready
spare and converged slowly. At 200 agents, 148 kernels were still resident 20 s
later. Gating on pool health released all of them at once, at the price of a
cold open when the pool is drained.

A native result shape is part of the type contract. A helper that returned the
atom `ok` where the typed API required `{ok, nil}` crashed the caller's `case`
and hung the open until its deadline. Test the refusal path of a native call
(stale bundle) as well as the success path.

Decide release from published facts only. The session actor reads cached
observations and treats an unknown count as live work, so it never waits on the
kernel owner and never releases a kernel it could not inspect.
