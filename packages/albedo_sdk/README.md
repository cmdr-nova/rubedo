# albedo_sdk

`albedo_sdk` defines Albedo's extension contracts and shared services.
Extensions use the supplied contexts and handles to reach host-owned behavior.

- [`extension`](src/albedo_sdk/extension.gleam) defines `Extension`, plugin
  contributions, startup, and owned preparation.
  [`host.Context`](src/albedo_sdk/host.gleam) carries kernel-call capabilities.
- [`command`](src/albedo_sdk/command.gleam),
  [`hook`](src/albedo_sdk/hook.gleam), and
  [`client_api`](src/albedo_sdk/client_api.gleam) define session commands, turn
  verdicts, and client HTTP operations.
- [`storage`](src/albedo_sdk/storage.gleam) exposes extension storage. SDK
  capability operations check declarations. SQL table ownership is a lint rule,
  not a runtime SQL restriction. The
  [storage contract](../../robot-docs/extensions.md#extension-storage) defines
  both.
- [`compaction`](src/albedo_sdk/compaction.gleam),
  [`transfer`](src/albedo_sdk/transfer.gleam),
  [`imagegen`](src/albedo_sdk/imagegen.gleam), and
  [`web_search`](src/albedo_sdk/web_search.gleam) define feature contracts.
  Provider declarations use `ModelContext` and `Upstream` in `extension`.
- [`settings`](src/albedo_sdk/settings.gleam),
  [`credentials`](src/albedo_sdk/credentials.gleam),
  [`http`](src/albedo_sdk/http.gleam), and
  [`skills/catalog`](src/albedo_sdk/skills/catalog.gleam) supply shared
  configuration, account, network, and skill operations.
- The host installs [`host_resources`](src/albedo_sdk/host_resources.gleam) and
  [`core_tables`](src/albedo_sdk/core_tables.gleam), owns
  [`store`](src/albedo_sdk/store.gleam), and runs
  [`oauth_flows`](src/albedo_sdk/oauth_flows.gleam). These are host integration
  APIs, not extension entrypoints.

See [the extensions reference](../../robot-docs/extensions.md).

The [extension API reference](../../docs/extension-api.md) documents the
detailed types and functions.
