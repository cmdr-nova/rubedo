# albedo_ext_google_ai_studio

`albedo_ext_google_ai_studio` connects Gemini profiles to the native Gemini
Developer API using Google AI Studio API keys.

In `albedo login`, choose **Other…**, then **Google AI Studio**. In the web
client, choose **Use an API key or endpoint instead** under **Settings →
Accounts**. Keep the prefilled Google endpoint and enter a key, or leave it
blank to use credentials on the daemon host. With no account pinned, AI Studio
prefers an available saved key for that endpoint, then `GOOGLE_API_KEY`, then
`GEMINI_API_KEY`. For a custom endpoint, supply a key intended for it.

- [`extension`](src/albedo_ext_google_ai_studio.gleam) returns the extension
  declaration.
- [`extension.gleam`](src/albedo_ext_google_ai_studio/extension.gleam)
  contributes the `google-ai-studio` model provider and catalog. The declaration
  requires the `models` extension.
- [`accounts`](src/albedo_ext_google_ai_studio/accounts.gleam) selects API keys
  and resolves their endpoints.
- [`catalog`](src/albedo_ext_google_ai_studio/catalog.gleam) supplies model
  lookup and listing. [`wire`](src/albedo_ext_google_ai_studio/wire.gleam) owns
  the native streaming and token-count routes.

See [typed key accounts](../../robot-docs/auth.md#typed-key-accounts).
