# albedo_ext_opencode_zen

`albedo_ext_opencode_zen` connects API-key profiles to the OpenCode Zen gateway
over Chat Completions.

- [`extension`](src/albedo_ext_opencode_zen.gleam) returns the extension
  declaration.
- [`extension.gleam`](src/albedo_ext_opencode_zen/extension.gleam) contributes
  the `opencode-zen` model provider and live model catalogs.
- Its request path applies the gateway's client identity and free-lane request
  shape before sending through the shared wire.
- [`accounts`](src/albedo_ext_opencode_zen/accounts.gleam) supplies the profile
  endpoint and key.

See [the auth reference](../../robot-docs/auth.md).
