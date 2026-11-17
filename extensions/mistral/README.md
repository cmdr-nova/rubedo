# albedo_ext_mistral

`albedo_ext_mistral` connects Mistral API-key and browser-sign-in accounts to
Mistral models.

- [`extension`](src/albedo_ext_mistral.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_mistral/extension.gleam) contributes login,
  the `mistral` model provider, and model lookup and listing.
- [`wire`](src/albedo_ext_mistral/wire.gleam) handles Mistral Chat Completions,
  thinking chunks, and replay conversion.
- Account selection supplies the API key used for each request.

See [the auth reference](../../robot-docs/auth.md).
