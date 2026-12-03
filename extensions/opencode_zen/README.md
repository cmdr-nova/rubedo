# OpenCode Zen (`albedo_ext_opencode_zen`)

`"opencode-zen"`
([`extension.gleam`](src/albedo_ext_opencode_zen/extension.gleam), on by
default) connects API-key profiles to the OpenCode Zen gateway with live model
discovery, including free `-free` models.

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `ModelsPlugin`, `ModelProviderPlugin` (`"opencode-zen"`)

Requests apply gateway client identity and free-lane headers over the shared
Chat Completions wire, using endpoints and keys supplied by
[`accounts.gleam`](src/albedo_ext_opencode_zen/accounts.gleam).

See [authentication](../../robot-docs/auth.md).
