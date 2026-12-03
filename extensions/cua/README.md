# albedo_ext_cua

`albedo_ext_cua` exposes native desktop automation to Python through
`cua-driver`. Off by default, requires nothing, declares no capabilities or
tables.

- [`extension`](src/albedo_ext_cua.gleam) exports `extension()`.
- [`extension.gleam`](src/albedo_ext_cua/extension.gleam) registers the `cua`
  Python module and its settings section.
- [`cua.py`](../../python/albedo_plugins/cua.py) manages the persistent
  `cua-driver` subprocess and JSON-RPC communication.

## Driver and actions

- `cua.configure(executable=..., socket=...)` overrides `$ALBEDO_CUA_DRIVER`,
  `$CUA_DRIVER_PATH`, `$ALBEDO_CUA_SOCKET`, `extensions.json` `"cua"` fields,
  and `PATH` lookup. `await cua.close()` ends the driver session.
- `apps`, `windows`, and `window` return `Window` handles. `observe` and
  `desktop` capture element trees and attach screenshots to the cell. `render`,
  `find`, and `one` inspect observations, while `zoom` captures cropped regions.
- `Window` methods default to background delivery, whereas desktop calls on
  `cua` default to foreground delivery. The plugin also exposes `clipboard`,
  `permissions`, `health`, `start_recording`, `stop_recording`,
  `recording_state`, `verify`, `tools`, and `call`. Driver failures raise
  `CuaError`.

## Related pages

- [The detached kernel](../../robot-docs/kernel.md)
- [Files extension](../files/README.md)
- [All robot docs](../../robot-docs/README.md)
