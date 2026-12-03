# Mistral (`albedo_ext_mistral`)

`"mistral"` ([`extension.gleam`](src/albedo_ext_mistral/extension.gleam), on by
default) connects Mistral API-key and browser-signed-in accounts to Mistral
models.

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `LoginPlugin`, `ModelsPlugin`, `ModelProviderPlugin`

[`wire.gleam`](src/albedo_ext_mistral/wire.gleam) normalizes streamed thinking
chunks, projects history replay for the selected reasoning effort without
mutating stored replay, and maps tool call IDs before delegating to the shared
Chat Completions codec. [`sign_in.gleam`](src/albedo_ext_mistral/sign_in.gleam)
handles PKCE browser sign-in, checks console return URLs, polls status, and
stores the resulting key account.

See [authentication](../../robot-docs/auth.md#sign-in) and
[provider requests](../../robot-docs/provider-requests.md).
