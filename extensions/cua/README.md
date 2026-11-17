# albedo_ext_cua

`albedo_ext_cua` controls native desktop applications through a persistent
cua-driver process in the Python kernel.

- [`extension`](src/albedo_ext_cua.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_cua/extension.gleam) contributes the `cua`
  Python module and driver settings.
- The [Python binding](../../python/albedo_plugins/cua.py) exposes app and
  window discovery, observations, input actions, clipboard access, and recording
  operations.
- `cua.configure` selects driver options, and `cua.close` ends the driver
  session.

See [the cua reference](../../robot-docs/cua.md).
