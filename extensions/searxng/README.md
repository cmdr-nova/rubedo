# SearXNG (`albedo_ext_searxng`)

`"searxng"` ([`extension.gleam`](src/albedo_ext_searxng/extension.gleam), off by
default) searches a configured SearXNG instance as a web-search provider.

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `SettingsPlugin` (`searxng`: `endpoint`), `SearchPlugin`
  (`"searxng"`)

Configure `searxng.endpoint` to an HTTP or HTTPS base URL without credentials,
query, or fragment (`{"searxng": {"endpoint": "http://localhost:8080"}}` in
`extensions.json`). There is no default instance, and the SearXNG server must
enable `json` in `search.formats`. Because
[`network.gleam`](../../packages/albedo_sdk/src/albedo_sdk/network.gleam)
defines no `"searxng"` service key in `services`, requests follow
`services.default` or connect directly. Searches return source links without a
written `answer`.

See [web search](../web_search/README.md) and
[outbound routes](../../robot-docs/network.md).
