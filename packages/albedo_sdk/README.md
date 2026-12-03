# albedo_sdk

`albedo_sdk` defines Albedo's extension contracts and shared services.
Extensions use the supplied contexts and handles to reach host-owned behavior.

## Extension and feature contracts

Extensions implement these contract modules to declare contributions, session
interactions, and provider or tool capabilities:

- [`extension`](src/albedo_sdk/extension.gleam) defines `Extension`, plugin
  contributions, startup, owned preparation, and the `ModelContext` and
  `Upstream` types used by provider declarations.
- [`host.Context`](src/albedo_sdk/host.gleam) carries kernel-call capabilities.
- [`command`](src/albedo_sdk/command.gleam) defines session commands.
- [`hook`](src/albedo_sdk/hook.gleam) defines turn hooks and verdicts.
- [`client_api`](src/albedo_sdk/client_api.gleam) defines declarative client
  HTTP operations.
- [`compaction`](src/albedo_sdk/compaction.gleam) defines request-history
  projection contracts.
- [`transfer`](src/albedo_sdk/transfer.gleam) defines session transfer
  contracts.
- [`imagegen`](src/albedo_sdk/imagegen.gleam) defines provider-neutral
  image-generation contracts.
- [`web_search`](src/albedo_sdk/web_search.gleam) defines web-search contracts.

## Storage and shared services

Extensions use these modules for persistence, settings, accounts, network
requests, and skills:

- [`storage`](src/albedo_sdk/storage.gleam) exposes extension storage. SDK
  capability operations check declarations, while SQL table ownership is a lint
  rule rather than a runtime SQL restriction. See the
  [storage contract](../../robot-docs/extensions.md#extension-storage) for both.
- [`settings`](src/albedo_sdk/settings.gleam) supplies configuration section and
  preference operations.
- [`credentials`](src/albedo_sdk/credentials.gleam) supplies shared account
  credential operations.
- [`http`](src/albedo_sdk/http.gleam) supplies buffered HTTP calls under
  Albedo's network policy.
- [`skills/catalog`](src/albedo_sdk/skills/catalog.gleam) supplies skill catalog
  and activation operations.

## Host integration modules

The host installs and runs these internal integration modules. They are not
extension entrypoints:

- [`host_resources`](src/albedo_sdk/host_resources.gleam) installs host-owned
  resources for assets, Python scripts, and TLS roots.
- [`core_tables`](src/albedo_sdk/core_tables.gleam) declares typed operations
  over core SQL tables injected by the host.
- [`store`](src/albedo_sdk/store.gleam) owns the store handle, reader pool, and
  core-table access for the host.
- [`oauth_flows`](src/albedo_sdk/oauth_flows.gleam) runs OAuth provider sign-in
  flows.

See [the extensions reference](../../robot-docs/extensions.md) and the
[extension API reference](../../docs/extension-api.md) for detailed types and
functions.
