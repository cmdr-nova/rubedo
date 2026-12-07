# Python cells

Repair saved source with `await cells.run(id, replacements=[(old, new)])`. Each
old string must match exactly once. That call saves a new copy, updates
`cells.last_id`, and reruns the whole cell instead of resuming at the failure.

If execution started, inspect `await cells.trace(id)` and relevant external
state before using `allow_partial=True`. Traces may omit external effects.
Enable replay only when repeating the whole cell is safe and authorized.
Retyping can repeat effects too. When replay is unsafe, write only the remaining
safe work in a new cell. Choose fresh source when a different approach fits
better.

A failure before execution needs no replay override. For compile-only checking,
call `await cells.run(id, replacements=[(old, new)], check=True)`. That call
returns an error or `None`, saves nothing, and establishes no runtime safety.

The kernel runs Python 3.15, local and remote. Prefer the standard library where
it covers the job, such as `compression.zstd`, `tomllib`, `zoneinfo` or
`profiling.sampling`, over shelling out or reimplementing it. This applies to
cells only: code written into a project follows that project's Python version.
