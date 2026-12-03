# Anthropic API (`albedo_ext_anthropic_api`)

`"anthropic-api"`
([`extension.gleam`](src/albedo_ext_anthropic_api/extension.gleam), on by
default) connects bearer-authenticated API-key profiles to custom Anthropic
Messages gateways. The extension follows the OpenAI-compatible provider's
profile selection and rotation rules and does not use Claude Code OAuth, Claude
Code identity headers, or the Anthropic Files API.

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ModelsPlugin`, `ModelProviderPlugin`

[`accounts.gleam`](src/albedo_ext_anthropic_api/accounts.gleam) selects
profile-bound key accounts.
[`wire.gleam`](src/albedo_ext_anthropic_api/wire.gleam) posts Messages requests
to `<baseUrl>/messages` and posts token counts to
`<baseUrl>/messages/count_tokens` with `anthropic-version: 2023-06-01`, never
sending gateway tokens as `x-api-key`. Include `/v1` in `baseUrl` when the
gateway expects that prefix. Discovery hits `<baseUrl>/models` without following
redirects and lists all returned models.

[`thinking.gleam`](src/albedo_ext_anthropic_api/thinking.gleam) maps Claude
model aliases (`thinking.claude_id`) to catalog facts and supported efforts
while sending the configured alias. Fast mode returns `FastUnavailable`.

`config.json` accepts a positive `imageEdge` limit capped by
`anthropic_images.max_edge`. Budgeted thinking rejects forced tool choices
(`any` or a named tool) before transport. Signed thinking blocks replay natively
only when `anthropic-api.blocks` details match the model, text, and tool calls.
Otherwise, replay falls back to portable replay.

See [authentication](../../robot-docs/auth.md),
[model lists](../../robot-docs/models.md#model-lists), and
[provider requests](../../robot-docs/provider-requests.md).
