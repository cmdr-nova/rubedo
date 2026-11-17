# albedo_ext_perplexity

`albedo_ext_perplexity` connects API-key profiles to Perplexity Agent API models
and the Search API.

- [`extension`](src/albedo_ext_perplexity.gleam) returns the extension
  declaration.
- [`extension.gleam`](src/albedo_ext_perplexity/extension.gleam) contributes the
  `perplexity` model provider, model lookup and listing, and fast-mode checks.
- [`search`](src/albedo_ext_perplexity/search.gleam) supplies the web-search
  provider and its settings.
- The model request path uses Responses through a profile-bound key-account
  pool.

See [the auth reference](../../robot-docs/auth.md).
