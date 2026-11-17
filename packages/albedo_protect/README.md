# albedo_protect

`albedo_protect` converts callback exceptions into values and runs cleanup in
the calling process.

- [`albedo_protect`](src/albedo_protect.gleam) exports `attempt` and `guarded`
  for string errors.
- `rescue` preserves a typed `Crash`, and `raise` raises it again with its
  original stack.
- `finally` runs cleanup after the callback. The
  [Erlang binding](src/albedo_protect_ffi.erl) implements the exception catches.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
