# albedo_ext_anthropic_api

`albedo_ext_anthropic_api` connects API-key profiles to custom Anthropic
Messages gateways.

- [`extension`](src/albedo_ext_anthropic_api.gleam) returns the extension
  declaration.
- [`extension.gleam`](src/albedo_ext_anthropic_api/extension.gleam) contributes
  the `anthropic-api` model provider and a model catalog, using profile-bound
  key accounts.
- [`wire`](src/albedo_ext_anthropic_api/wire.gleam) encodes Messages requests
  and reduces responses through the shared Anthropic package. Fast mode returns
  an unavailable result.

See [the auth reference](../../robot-docs/auth.md).
