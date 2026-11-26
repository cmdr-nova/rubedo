# Web search

The `web-search` extension supplies the Python kernel's `web_search` function.
It delegates searches to eligible provider extensions. See
[`extension.gleam`](../extensions/web_search/src/albedo_ext_web_search/extension.gleam)
and the [web client](web.md).

## Search interface

`await web_search(query, limit=8)` returns a record with `answer` and `sources`.
Each source has `title`, `url`, `snippet`, and `published`. The host rejects a
blank query and limits outside 1 through 50.
[`web_search.py`](../python/albedo_plugins/web_search.py) formats the result and
records a `web` trace activity. The provider response is external content.

## Provider order

[`order.gleam`](../extensions/web_search/src/albedo_ext_web_search/order.gleam)
reads `order` and `off` from the `web-search` settings section. Named providers
come first in saved order. Omitted providers follow in registry order. Providers
in `off` are skipped.
[`search`](../extensions/web_search/src/albedo_ext_web_search/extension.gleam)
tries the next provider when one fails or returns an empty answer and no
sources. If none answers, it returns an `unavailable` error with the failures or
an instruction to enable a provider.

The [Claude adapter](../extensions/claude/src/albedo_ext_claude/search.gleam)
requires a server tool call named `web_search` before it accepts the answer. It
lists cited sources first, followed by search results in stream order. It keeps
the first source for each URL and applies the caller's limit.

## Use a SearXNG instance

Enable the
[SearXNG extension](../extensions/searxng/src/albedo_ext_searxng/extension.gleam)
globally in `/extensions`. Set `searxng.endpoint` to your instance's base URL in
`extensions.json`, for example
`{"searxng": {"endpoint": "http://localhost:8080"}}`. The daemon must be able to
reach that URL. There is no default instance. Enable `json` in the instance's
[`search.formats`](https://docs.searxng.org/dev/search_api.html).

Put SearXNG first in `/web-search` to prefer it. Turn off the other providers if
a failed or empty search should not send the query to another provider. SearXNG
returns sources without a written answer.

## Settings service

[`service.gleam`](../extensions/web_search/src/albedo_ext_web_search/service.gleam)
exposes `/extensions/web-search/providers` and provider changes. The
`/web-search` command opens the provider selection in the
[terminal client](tui.md). The web client has a corresponding settings section.
Provider availability depends on the extensions loaded for the session.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Extensions](extensions.md)
- [Model authentication](auth.md)
