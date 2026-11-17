# albedo_ext_browser

`albedo_ext_browser` adds Chrome and Chromium control over CDP to the Python
kernel.

- [`extension`](src/albedo_ext_browser.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_browser/extension.gleam) contributes the
  `browser` Python module and its model instructions.
- The [Python binding](../../python/albedo_plugins/browser/__init__.py) exposes
  `browser.spawn`, `browser.connect`, page creation, observations, input
  actions, screenshots, and JavaScript evaluation.
- Browser handles expose `close` to end the connection and any owned browser
  process.

See [the kernel reference](../../robot-docs/kernel.md).
