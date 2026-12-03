# albedo_ext_cua

`albedo_ext_cua` exposes native desktop automation to Python through
`cua-driver`. The `cua` extension is off by default, has no extension
dependencies, and declares no capabilities or tables.

- [`extension`](src/albedo_ext_cua.gleam) exports `extension()`.
- [`extension.gleam`](src/albedo_ext_cua/extension.gleam) registers the `cua`
  Python module and its settings section.
- [`cua.py`](../../python/albedo_plugins/cua.py) manages the persistent
  `cua-driver` subprocess and JSON-RPC communication.

## Driver and actions

- `cua.configure(executable=..., socket=...)` takes precedence over
  `$ALBEDO_CUA_DRIVER`, `$CUA_DRIVER_PATH`, `$ALBEDO_CUA_SOCKET`, `"cua"` fields
  in `extensions.json`, and `PATH` lookup. The daemon sends the saved fields
  through `cua.settings`. Call `await cua.close()` to end the driver session.
  The [helper supervisor](../../python/albedo_helper_lifetime.py) also stops the
  driver process group if the kernel exits abruptly.
- `apps`, `windows`, and `window` return `Window` handles. `observe` and
  `desktop` capture element trees and attach screenshots to the cell. `render`,
  `find`, and `one` inspect observations, and `zoom` captures cropped regions.
- `Window` methods default to background delivery, whereas desktop calls on
  `cua` default to foreground delivery.
- Additional helpers expose `clipboard`, `permissions`, `health`,
  `start_recording`, `stop_recording`, `recording_state`, `verify`, `tools`, and
  `call`. Driver failures raise `CuaError`.

## Related pages

- [The detached kernel](../../robot-docs/kernel.md)
- [Files extension](../files/README.md)
- [All robot docs](../../robot-docs/README.md)
