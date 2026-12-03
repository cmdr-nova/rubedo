# View (`albedo_ext_view`)

`"view"` ([`extension.gleam`](src/albedo_ext_view/extension.gleam), off by
default) renders files and Git diffs as syntax-highlighted PNG images for model
code review. This extension requires
[`albedo-render`](../../native/render/README.md).

- **Requires**: `["run", "files"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ToolPlugin` (`view` Python module)

[`view.py`](../../python/albedo_plugins/view.py) exposes `view_code` (up to 80
display rows per page) and `view_diff` (`git diff`), calling `albedo-render` and
attaching rendered PNGs to the cell output.

See [files](../files/README.md).
