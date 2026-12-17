# Python kernel and bindings

The Python kernel executes session cells, supervises jobs, and connects
model-facing Python bindings to daemon host calls. These modules make up the
kernel runtime:

- [`albedo_kernel.py`](albedo_kernel.py) starts
  [`albedo_cells.main`](runtime/cells/albedo_cells.py) using the environment and
  lifecycle supplied by the daemon.
- [`albedo_cell_compile.py`](runtime/cells/albedo_cell_compile.py) compiles
  cells, runs AST safety guards, formats tracebacks, captures definitions, and
  provides the protected cell namespace.
- [`albedo_cell_invoke.py`](runtime/cells/albedo_cell_invoke.py) serves remote
  owner invoke calls, live handle retention, chained calls, and output-tail
  mirroring.
- [`albedo_cell_tools.py`](runtime/cells/albedo_cell_tools.py) implements
  model-facing cell bindings (`cells`, `output`, `show_media`, `display`,
  `parallel`, `end_turn`).
- [`albedo_cell_jobs.py`](runtime/cells/albedo_cell_jobs.py) tracks backgrounded
  cell jobs, sidecar persistence, kernel snapshot/restore state, and completion
  wakes.
- [`albedo_cell_memory.py`](runtime/cells/albedo_cell_memory.py) runs the
  memory-cap guard, stops runaway cell threads, and snapshots before memory-cap
  restarts.
- [`albedo_protocol.py`](runtime/wire/albedo_protocol.py) defines checked JSON
  messages for execution, replies, interrupts, state, and job operations.
- [`albedo_api.py`](albedo_api.py) defines `PythonApi` and the host-call and
  output interfaces that plugin `setup` functions receive.
- [`albedo_plugins`](albedo_plugins) contains the bindings selected by extension
  declarations.
- [`albedo_state.py`](runtime/cells/albedo_state.py) handles namespace
  snapshots.
- [`albedo_output.py`](runtime/cells/albedo_output.py) handles captured output.

Kernel entry scripts live at the root. Most implementation modules live under
`runtime/` by responsibility. [`albedo_layout.py`](albedo_layout.py) puts those
directories on the kernel's import path before startup, so their bare module
names and existing snapshot references still resolve. For a direct checkout
probe with `python/` on the import path, import `albedo_api` before importing
kernel modules or bindings. The test shell and static checks use the same source
roots.

The built-in `albedo_plugins` namespace spans the binding groups and the
original package directory. All portions share the same public import namespace.
The kernel pins the shipped portions before the workspace joins the import path,
including for plugins that load dependencies lazily.

See [the kernel reference](../robot-docs/kernel.md).
