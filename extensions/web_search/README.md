# albedo_ext_web_search

`albedo_ext_web_search` searches the web through enabled search providers in the
user's configured order.

- [`extension`](src/albedo_ext_web_search.gleam) returns the extension
  declaration.
- The [Python binding](../../python/albedo_plugins/web_search.py) exposes
  `web_search(query, limit=8)` and returns an answer with source records.
- [`extension.gleam`](src/albedo_ext_web_search/extension.gleam) contributes
  `/web-search`, its client operation, and the kernel route.
  [`service`](src/albedo_ext_web_search/service.gleam) exposes provider
  selection.
- [`order`](src/albedo_ext_web_search/order.gleam) reads provider order and
  disabled providers. The search callback tries later providers after a failure
  or empty result.

See [the web search reference](../../robot-docs/web-search.md).
