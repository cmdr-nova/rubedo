# Python kernel and bindings

The Python kernel executes session cells, supervises jobs, and connects
model-facing Python bindings to daemon host calls. These modules make up the
kernel runtime:

- [`albedo_kernel.py`](albedo_kernel.py) starts
  [`albedo_cells.main`](albedo_cells.py) using the environment and lifecycle
  supplied by the daemon.
- [`albedo_protocol.py`](albedo_protocol.py) defines checked JSON messages for
  execution, replies, interrupts, state, and job operations.
- [`albedo_api.py`](albedo_api.py) defines `PythonApi` and the host-call and
  output interfaces that plugin `setup` functions receive.
- [`albedo_plugins`](albedo_plugins) contains the bindings selected by extension
  declarations.
- [`albedo_state.py`](albedo_state.py) handles namespace snapshots.
- [`albedo_output.py`](albedo_output.py) handles captured output.

See [the kernel reference](../robot-docs/kernel.md).
