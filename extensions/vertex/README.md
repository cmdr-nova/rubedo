# Google Vertex AI (`albedo_ext_vertex`)

`"vertex"` ([`extension.gleam`](src/albedo_ext_vertex/extension.gleam), on by
default) connects Gemini profiles to Google Vertex AI using Application Default
Credentials. It handles Gemini models only (Claude models use
[`claude`](../claude/README.md), [`bedrock`](../bedrock/README.md), or
[`antigravity`](../antigravity/README.md)).

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ModelProviderPlugin` (`"google-vertex"`)

The resolver builds Vertex Gemini requests using the profile's project and
location settings and acquires ADC tokens for upstream calls.

See [authentication](../../robot-docs/auth.md).
