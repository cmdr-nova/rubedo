# albedo_protect

`albedo_protect` converts callback exceptions into values and runs cleanup in
the calling process. Its [Erlang binding](src/albedo_protect_ffi.erl) catches
exceptions, and [`albedo_protect`](src/albedo_protect.gleam) exports these
helpers:

- `attempt` and `guarded` return string errors on failure.
- `rescue` preserves a typed `Crash`, and `raise` raises it again with its
  original stack.
- `finally` runs cleanup after the callback.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
