# OpenCode Go (`albedo_ext_opencode_go`)

`"opencode-go"`
([`extension.gleam`](src/albedo_ext_opencode_go/extension.gleam), on by default)
connects OpenCode Console OAuth or API-key accounts to the OpenCode Go
multi-model gateway, rotating across keys on rate limits.

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `LoginPlugin`, `ModelsPlugin`, `ModelProviderPlugin`
  (`"opencode-go"`), `QuotaPlugin`

[`wire.gleam`](src/albedo_ext_opencode_go/wire.gleam) handles Chat Completions,
Responses, Anthropic Messages, and Gemini routes, while
[`accounts.gleam`](src/albedo_ext_opencode_go/accounts.gleam) manages account
selection and tokens.

See [authentication](../../robot-docs/auth.md).
