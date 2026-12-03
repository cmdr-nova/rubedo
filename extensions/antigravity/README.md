# Antigravity (`albedo_ext_antigravity`)

`"antigravity"`
([`extension.gleam`](src/albedo_ext_antigravity/extension.gleam), off by
default) connects Google Antigravity accounts to Cloud Code Assist Gemini and
Claude model inference, web search, and quota reads.

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `antigravity_request_state`
- **Plugins**: `CleanPlugin`, `TransferPlugin`, `LoginPlugin`, `ModelsPlugin`,
  `ModelProviderPlugin`, `SearchPlugin`, `SettingsPlugin`, `QuotaPlugin`

[`catalog.gleam`](src/albedo_ext_antigravity/catalog.gleam) supplies models,
[`accounts.gleam`](src/albedo_ext_antigravity/accounts.gleam) manages account
rotation and tokens, and
[`discovery.gleam`](src/albedo_ext_antigravity/discovery.gleam) refreshes
versions from the updater manifest over the `antigravity`
[outbound route](../../robot-docs/network.md).

## Request identity and counters

[`wire.gleam`](src/albedo_ext_antigravity/wire.gleam) derives each session's
cascade UUID from the Albedo session ID so every session, fork, and child starts
its own root cascade. `sessionId` is signed FNV-1a64 over the UTF-8 session ID.
The extension preserves the envelope's `requestId` across signature-only
resends. Session title requests (`Options.purpose = SessionTitle`) encode as
`requestType: checkpoint` with a `checkpoint/<uuid>` ID and omit agent labels,
while normal turns use `agent`.

[`counter.gleam`](src/albedo_ext_antigravity/counter.gleam) stores one row per
conversation in `antigravity_request_state` with a random trajectory UUID and
the next index. Before each envelope (including signature resends, quota
retries, and searches, but not titles), the writer reserves
`<trajectory>-<index>`. SQL errors or counter exhaustion block sending rather
than resetting. Deleting a session removes its row.
[`transfer.gleam`](src/albedo_ext_antigravity/transfer.gleam) excludes counters
so target daemons allocate local trajectories, while synthetic
[proxy identities](../proxy/README.md#state) retain rows indefinitely.

[`identity.gleam`](src/albedo_ext_antigravity/identity.gleam) uses the
`darwin/arm64` reference identity, fallback release `2.32.1` (paired with build
`1021296516` in `cl`), and `ALBEDO_ANTIGRAVITY_VERSION` overrides everywhere
except discovery. Because Antigravity targets one fixed Google endpoint,
[`antigravity_upstream_test.gleam`](../../apps/albedo/test/albedo/composition/antigravity_upstream_test.gleam)
tests the adapter in-process with `resolve_with`.

See [authentication](../../robot-docs/auth.md) and
[provider requests](../../robot-docs/provider-requests.md).
