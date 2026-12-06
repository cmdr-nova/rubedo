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
selection and tokens. A model's route is the api the gateway lists for it in
`/models` (`recommended_api`, or the model's only `api` key), which
[`catalog.gleam`](src/albedo_ext_opencode_go/catalog.gleam) saves per endpoint
when it fetches that list. A model the list has not named yet, or names an api
albedo does not read, falls back to its name: `gemini-` takes Gemini, `claude-`
(and `minimax-m2.7`) Messages, `gpt-`, `grok-`, `muse-spark-` and `subq-`
Responses, and the rest Chat Completions.

See [authentication](../../robot-docs/auth.md).
