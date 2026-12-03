# Claude (`albedo_ext_claude`)

`"claude"` ([`extension.gleam`](src/albedo_ext_claude/extension.gleam), on by
default) connects Claude Pro and Max OAuth accounts and Console API keys to
Anthropic Messages, web search, and quota tracking. Custom Anthropic gateways
use [`anthropic-api`](../anthropic_api/README.md) instead.

- **Requires**: `["models"]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `LoginPlugin`, `ModelsPlugin`, `ModelProviderPlugin`,
  `SearchPlugin`, `SettingsPlugin`, `QuotaPlugin`

The extension splits account management, request wiring, and search across three
modules:

- [`accounts.gleam`](src/albedo_ext_claude/accounts.gleam) owns OAuth exchange,
  credential selection, and quota recovery.
- [`wire.gleam`](src/albedo_ext_claude/wire.gleam) adds OAuth identity and beta
  headers (including `extended-cache-ttl-2025-04-11`, effort, and model-gated
  fast-mode betas) and calls `https://api.anthropic.com/v1/messages`.
- [`search.gleam`](src/albedo_ext_claude/search.gleam) backs Claude's
  `web-search` provider, requiring a server `web_search` tool call and
  deduplicating sources by URL with cited sources first.

## Files API image uploads

[`files.gleam`](src/albedo_ext_claude/files.gleam) uploads images with four
linked workers and falls back inline on errors or cache contention. Cached file
handles persist per account in `claude-files.json` (content hashes mapped to
`id`, `bytes`, and optional `expires_at`).

Short cache reads and merges take `albedo_file.with_lock`. Uploads use a single
daemon-wide batch slot with a 50 ms `Within` wait so contention never blocks
sends. A 4xx file error quarantines the caller process, bumps the account's
in-memory generation before purging, and discards in-flight uploads from older
generations.

See [authentication](../../robot-docs/auth.md) and
[provider requests](../../robot-docs/provider-requests.md).
