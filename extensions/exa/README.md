# albedo_ext_exa

`albedo_ext_exa` calls the Exa Search API as a web-search provider.

- [`extension`](src/albedo_ext_exa.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_exa/extension.gleam) registers the `exa`
  search provider and an endpoint setting.
- The search callback reads `exa.apiKey` from credentials, posts the query, and
  returns SDK search sources.
- The [web-search extension](../web_search/README.md) exposes the model-facing
  search call and provider ordering.

See [the web search reference](../../robot-docs/web-search.md).
