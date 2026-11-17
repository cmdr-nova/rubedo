# albedo_ext_view

`albedo_ext_view` renders code and diffs as syntax-highlighted images for model
review.

- [`extension`](src/albedo_ext_view.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_view/extension.gleam) contributes the
  `view` Python module and requires `run` and `files`.
- The [Python binding](../../python/albedo_plugins/view.py) exposes `view_code`
  for file ranges and `view_diff` for Git changes.
- The binding calls [albedo-render](../../native/render/README.md) and attaches
  the resulting images to the cell.

See [the files reference](../../robot-docs/files.md).
