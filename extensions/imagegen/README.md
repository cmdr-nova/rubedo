# albedo_ext_imagegen

`albedo_ext_imagegen` coordinates image-generation calls and reference editing
through enabled provider drivers.

- [`extension`](src/albedo_ext_imagegen.gleam) returns the extension
  declaration.
- The [Python binding](../../python/albedo_plugins/imagegen.py) exposes
  `imagegen.providers`, `references`, and `generate`.
- [`extension.gleam`](src/albedo_ext_imagegen/extension.gleam) starts shared
  call admission and prepares session-owned routes. Provider extensions supply
  authenticated generation callbacks.
- The Python binding reads local references and publishes returned image files
  and cell attachments.

See [the imagegen reference](../../robot-docs/imagegen.md).
