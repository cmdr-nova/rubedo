# albedo_ext_antigravity

`albedo_ext_antigravity` connects Google Antigravity accounts to Cloud Code
Assist model and search requests.

- [`extension`](src/albedo_ext_antigravity.gleam) returns the extension
  declaration.
- [`extension.gleam`](src/albedo_ext_antigravity/extension.gleam) contributes
  browser OAuth login, the `antigravity` model provider, web search, search
  settings, and quota reads.
- [`catalog`](src/albedo_ext_antigravity/catalog.gleam) supplies the model
  catalog. [`accounts`](src/albedo_ext_antigravity/accounts.gleam) owns account
  selection and token access.
- [`counter`](src/albedo_ext_antigravity/counter.gleam) owns request counters,
  with cleanup and transfer contributions declared by the extension.

See [the auth reference](../../robot-docs/auth.md).
