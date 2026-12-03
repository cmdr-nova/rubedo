# OpenAI (`albedo_ext_openai`)

`"openai"` ([`extension.gleam`](src/albedo_ext_openai/extension.gleam), on by
default) connects API-key profiles to OpenAI-compatible Responses and Chat
Completions endpoints.

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ModelsPlugin`, `ModelProviderPlugin` (`"openai"`), `QuotaPlugin`

`pool` constructs profile-bound key-account clients over
[`albedo_openai`](../../packages/albedo_openai/README.md), and `QuotaPlugin`
reads profile usage without adding OAuth login. Turn and title requests send
`user-agent: albedo` and `session-id` (when the session ID is plain header text:
letters, digits, `-`, `.`, `_`) without adding extra request-body fields.

See [authentication](../../robot-docs/auth.md).
