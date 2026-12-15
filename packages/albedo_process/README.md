# albedo_process

`albedo_process` provides process coordination and shared-value helpers for the
Erlang runtime.

## Coordination and workers

These modules label processes, bound calls, and coordinate concurrent work:

- [`albedo_process`](src/albedo_process.gleam) labels processes, names
  callbacks, generates VM-unique integers, and starts or stops linked workers.
- [`albedo_process/actor_call`](src/albedo_process/actor_call.gleam) makes
  monitored calls.
- [`albedo_process/within`](src/albedo_process/within.gleam) bounds helper work
  by a deadline.
- [`albedo_process/parallel`](src/albedo_process/parallel.gleam) runs bounded
  worker maps.
- [`albedo_process/lock`](src/albedo_process/lock.gleam) serializes work by key.
- [`albedo_process/once`](src/albedo_process/once.gleam) starts at most one
  background job per key.

## State, caches, and wakeups

These modules manage shared process state, registries, and one-shot wakeups:

- [`albedo_process/atomic`](src/albedo_process/atomic.gleam) wraps lock-free
  64-bit BEAM `atomics` arrays.
- [`albedo_process/flag`](src/albedo_process/flag.gleam) stores per-process
  boolean flags in the calling process's dictionary.
- [`albedo_process/memo`](src/albedo_process/memo.gleam) stores expiring values.
- [`albedo_process/pinned`](src/albedo_process/pinned.gleam) stores rarely
  changed values for the VM lifetime.
- [`albedo_process/registry`](src/albedo_process/registry.gleam) exposes typed
  keyed handles over named ETS tables.
- [`albedo_process/subscriptions`](src/albedo_process/subscriptions.gleam)
  provides one-shot keyed wakeups.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
