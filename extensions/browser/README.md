# Browser (`albedo_ext_browser`)

`"browser"` ([`extension.gleam`](src/albedo_ext_browser/extension.gleam), on by
default) exposes Chrome and Chromium automation over CDP to the Python kernel.

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ToolPlugin` (`browser` Python module), `StartupPlugin` (returns
  the view service and its kernel route as `StartedService` and `StartedTool`)

[`browser/__init__.py`](../../python/albedo_plugins/browser/__init__.py)
provides CDP browser automation across four areas:

- Session lifecycle and navigation include `browser.spawn`, `browser.connect`,
  `new_page`, and navigation helpers.
- DOM snapshots include `page.observe`, `browser.render`, `browser.find`, and
  `browser.one`.
- Input actions include `click`, `fill`, `type`, `select`, `hover`, `press`,
  `drag`, and `click_text`.
- Waiting, screenshots, and evaluation include `wait_for`, `wait_for_change`
  (which measures canvas regions while discounting shimmer during the first two
  seconds), `screenshot` (which attaches to the cell), and `evaluate`.

Browser handles expose `close` to end the CDP connection and any spawned browser
process. A spawned browser
[closes itself](../../robot-docs/browser-view.md#idle-close) after five minutes
in which the kernel made no call on it and nobody gave input in its web view.
The [launcher](../../python/albedo_plugins/browser/launch.py),
[session](../../python/albedo_plugins/browser/session.py) and
[page](../../python/albedo_plugins/browser/page.py) share
[cancellation handling](../../python/albedo_plugins/browser/cleanup.py) so a
cancelled caller waits for bounded cleanup to finish. Failures raise
`BrowserError` or `SelectionError`.

[`service`](src/albedo_ext_browser/service.gleam) and
[`rpc`](src/albedo_ext_browser/rpc.gleam) let a person watch the browser in the
web client, and [`registry`](src/albedo_ext_browser/registry.gleam) keeps what
each session registered.

See [the detached kernel](../../robot-docs/kernel.md) and
[the browser view](../../robot-docs/browser-view.md).
