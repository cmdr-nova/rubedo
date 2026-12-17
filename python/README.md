# Python kernel and bindings

The Python kernel executes session cells, supervises jobs, and connects
model-facing Python bindings to daemon host calls. These modules make up the
kernel runtime:

- [`albedo_kernel.py`](albedo_kernel.py) starts
  [`albedo_cells.main`](albedo_cells.py) using the environment and lifecycle
  supplied by the daemon.
- [`albedo_cell_compile.py`](albedo_cell_compile.py) compiles cells, runs AST
  safety guards, formats tracebacks, captures definitions, and provides the
  protected cell namespace.
- [`albedo_cell_invoke.py`](albedo_cell_invoke.py) serves remote owner invoke
  calls, live handle retention, chained calls, and output-tail mirroring.
- [`albedo_cell_tools.py`](albedo_cell_tools.py) implements model-facing cell
  bindings (`cells`, `output`, `show_media`, `display`, `parallel`, `end_turn`).
- [`albedo_cell_jobs.py`](albedo_cell_jobs.py) tracks backgrounded cell jobs,
  sidecar persistence, kernel snapshot/restore state, and completion wakes.
- [`albedo_cell_memory.py`](albedo_cell_memory.py) runs the memory-cap guard,
  stops runaway cell threads, and snapshots before memory-cap restarts.
- [`albedo_protocol.py`](albedo_protocol.py) defines checked JSON messages for
  execution, replies, interrupts, state, and job operations.
- [`albedo_api.py`](albedo_api.py) defines `PythonApi` and the host-call and
  output interfaces that plugin `setup` functions receive.
- [`albedo_plugins`](albedo_plugins) contains the bindings selected by extension
  declarations.
- [`albedo_state.py`](albedo_state.py) handles namespace snapshots.
- [`albedo_output.py`](albedo_output.py) handles captured output.

See [the kernel reference](../robot-docs/kernel.md).
