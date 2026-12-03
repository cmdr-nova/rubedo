# Browser (`albedo_ext_browser`)

`"browser"` ([`extension.gleam`](src/albedo_ext_browser/extension.gleam), on by
default) exposes Chrome and Chromium automation over CDP to the Python kernel.

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ToolPlugin` (`browser` Python module)

[`browser/__init__.py`](../../python/albedo_plugins/browser/__init__.py)
provides `browser.spawn`, `browser.connect`, `new_page`, navigation, DOM
snapshots (`page.observe`, `browser.render`, `browser.find`, `browser.one`),
input actions (`click`, `fill`, `type`, `select`, `hover`, `press`, `drag`,
`click_text`), `wait_for`, `wait_for_change` (measuring canvas regions while
discounting shimmer during the first two seconds), `screenshot` (attaching to
the cell), and `evaluate`. Browser handles expose `close` to end the CDP
connection and any spawned browser process. Failures raise `BrowserError` or
`SelectionError`.

See [the detached kernel](../../robot-docs/kernel.md).
