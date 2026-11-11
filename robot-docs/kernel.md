# The detached kernel

A session's Python kernel runs cells in a process separate from the daemon. The
daemon opens or reattaches to it through
[`kernel.open`](../src/albedo/harness/extensions/python/kernel.gleam). The
Python entry point is [`albedo_kernel.py`](../priv/python/albedo_kernel.py),
which starts [`albedo_cells.main`](../priv/python/albedo_cells.py). Kernel
namespace snapshots are described in [Python kernel state](kernel-state.md).

## Execution and results

[`kernel.execute` and `execute_saved`](../src/albedo/harness/extensions/python/kernel.gleam)
send code and a deadline to the kernel. Code is limited to 1 MiB and the timeout
to 1 through 3,600,000 milliseconds. An outcome has an ID, status, text output,
value, truncation flag, images, image errors, and an optional duration. Status
is `ok`, `error`, `interrupted`, or `backgrounded`.

The interface also reports `Unavailable`, `Busy`, `Lost`, `Invalid`, and
`Detached` errors. `Detached` means a cell exceeded its deadline while the
kernel was unreachable. The cell continues there and its result is journaled
when the kernel returns. A caller must not assume that retrying a detached cell
has no side effects.

## Process jobs

Use
[`run(program, *args, cwd=..., env=...)`](../priv/python/albedo_plugins/run.py)
for external programs. It starts a job immediately and returns a handle. Pass
arguments separately and use `cwd` for the working directory. For captured text,
`await run("git", "status").text()` waits for completion and checks the exit
status.

Bind a job before awaiting it when later calls need its handle. Start
independent jobs before waiting for their results. Read bounded previews with
`job.tail` or use the output-read interface for larger results. Do not treat a
preview as complete output. The job and capture implementations are in
[run.py](../priv/python/albedo_plugins/run.py) and
[albedo_capture.py](../priv/python/albedo_capture.py).

## Session layer

[`link.gleam`](../src/albedo/harness/extensions/python/link.gleam) stores a
session's kernel record, unacknowledged frames, and host-call ledger.
Reattachment resends pending frames. The ledger distinguishes a fresh call, an
answered call, and a call started by an earlier daemon whose effects are
unknown. The latter is not evidence that the call had no effect.

The outbox retains at most 2,048 frames and 67,108,864 bytes per kernel. Past
either limit it drops the oldest frames. The database record also identifies the
daemon home that owns the kernel, so a daemon using a copied database does not
claim another daemon's processes.

## Opening and replacing kernels

[`open_inner`](../src/albedo/harness/extensions/python/kernel.gleam) reconciles
staged records and tries to reattach before starting a fresh kernel. For a local
fresh boot, if the current Python tree fails to start, it can try the last tree
that booted successfully. A remote kernel uses a staged bundle and does not have
that local fallback. Opening with a spare also requires spare cleanup to
succeed.

[`upgrade`](../src/albedo/harness/extensions/python/kernel.gleam) snapshots the
old namespace, starts a replacement, and restores state before retiring the old
kernel and its jobs. The returned `Carried` information records what survived
and what did not. A snapshot is not a guarantee that every Python object or
running job can be carried. See [Python kernel state](kernel-state.md).

[`runtime/kernels.gleam`](../src/albedo/harness/runtime/kernels.gleam) owns
runtime operations for opening, staging, upgrading, stopping, and reconciling
kernels. The Python interface exposes job inspection, interruption, stopping,
and liveness operations in
[`kernel.gleam`](../src/albedo/harness/extensions/python/kernel.gleam).

## Fresh spare kernels

The [runtime kernel owner](../src/albedo/harness/runtime/kernels.gleam) handles
opens that use a spare. [albedo_spare.py](../priv/python/albedo_spare.py)
implements the Python spare path. Keep adoption and cleanup in those owners
rather than adding another pool in daemon handlers. See
[extension lifecycle guidance](contributing.md#preserve-extension-lifecycle-boundaries).

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Python kernel state](kernel-state.md)
- [Files extension](files.md)
- [Image generation](imagegen.md)
