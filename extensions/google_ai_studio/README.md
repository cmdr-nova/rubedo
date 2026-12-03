# Google AI Studio (`albedo_ext_google_ai_studio`)

`"google-ai-studio"`
([`extension.gleam`](src/albedo_ext_google_ai_studio/extension.gleam), on by
default) connects Gemini profiles to the native Gemini Developer API using API
keys.

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `KeyEnvironmentPlugin`, `ModelsPlugin`, `ModelProviderPlugin`

## Setup and key resolution

In `albedo login`, choose **Other**, then **Google AI Studio**. In the web
client under **Accounts** in **Settings**, choose **Use an API key or endpoint
instead**. Keep the prefilled Google endpoint or configure a custom base URL.
Leave the key blank to use host environment variables (`GOOGLE_API_KEY`, then
`GEMINI_API_KEY`).
[`accounts.gleam`](src/albedo_ext_google_ai_studio/accounts.gleam) selects keys
and endpoints, and
[`catalog.gleam`](src/albedo_ext_google_ai_studio/catalog.gleam) serves model
lookup and listing.

## Wire protocol

[`wire.gleam`](src/albedo_ext_google_ai_studio/wire.gleam) streams generation at
`models/{id}:streamGenerateContent?alt=sse` using the shared
[Gemini request](../../packages/albedo_gemini/src/albedo_gemini/request.gleam)
and [stream](../../packages/albedo_gemini/src/albedo_gemini/stream.gleam)
codecs. It also counts tokens at `models/{id}:countTokens` wrapped in
`generateContentRequest` (`totalTokens`). Both routes authenticate with
`x-goog-api-key`. Replay preserves assistant text and tool calls, sends a
placeholder instead of native tool-call thought signatures, and omits signed
thinking parts.

See [typed key accounts](../../robot-docs/auth.md#typed-key-accounts) and
[provider requests](../../robot-docs/provider-requests.md).
