# Anthropic API (`albedo_ext_anthropic_api`)

`"anthropic-api"`
([`extension.gleam`](src/albedo_ext_anthropic_api/extension.gleam), on by
default) connects bearer-authenticated API-key profiles to custom Anthropic
Messages gateways. The extension follows the OpenAI-compatible provider's
profile selection and rotation rules and does not use Claude Code OAuth, Claude
Code identity headers.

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

For gateways that support Anthropic's message-threads beta, a caller can opt in
while still supplying the full history. The wire sends only messages after the
last assistant turn on a continuation and omits `system` and `tools`. On a
thread-specific continuation refusal it retries once with a new thread and the
full request. If the server refuses the create with a thread error, the wire
sends the full request once without a thread or its beta. Both retries happen
before delivering any events. The completed turn's `thread` is the message ID
for the next continuation, and is empty when the reply came without a thread.
Token counting does not use threads.

[`thinking.gleam`](src/albedo_ext_anthropic_api/thinking.gleam) maps Claude
model aliases (`thinking.claude_id`) to catalog facts and supported efforts
while sending the configured alias. Fast mode returns `FastUnavailable`.

`config.json` accepts a positive `imageEdge` limit capped by
`anthropic_images.max_edge`, and `uploadImages: true` to upload each picture
once through `<baseUrl>/files` (the Anthropic Files API, as albedo's
[proxy](../proxy/README.md#files) also serves it) and send it by file id after,
instead of inline in every request. Uploads go through
[`sdk/anthropic_files`](../../packages/albedo_sdk/src/albedo_sdk/anthropic_files.gleam)
with the gateway key as a bearer token and are cached per gateway and key in
`anthropic-api-files.json`. A failed upload sends the picture inline, and a 4xx
that names a file id purges the cache. Counting a request sends its pictures
inline. Leave `uploadImages` off for a gateway without a Files API. Budgeted
thinking rejects forced tool choices (`any` or a named tool) before transport.
Signed thinking blocks replay natively only when `anthropic-api.blocks` details
match the model, text, and tool calls. Otherwise, replay falls back to portable
replay.

See [authentication](../../robot-docs/auth.md),
[model lists](../../robot-docs/models.md#model-lists), and
[provider requests](../../robot-docs/provider-requests.md).
