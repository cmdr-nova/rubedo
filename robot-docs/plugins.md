# Plugins

Plugins are contributions declared by an [extension](extensions.md), not independently installed packages. [`Plugin`](../src/albedo/harness/extension.gleam) defines the host contracts.

## Session contributions

`ContextPlugin` loads workspace context. `ToolPlugin` declares instructions, tools, Python modules, and routes without allocating resources or doing I/O in the declaration. `ManagedPlugin` prepares a session contribution. `OwnedManagedPlugin` adds a preparation owner for resources that must survive handoff safely. `CommandPlugin` contributes session commands. See [extension.gleam](../src/albedo/harness/extension.gleam).

[`composition.gleam`](../src/albedo/harness/extension/composition.gleam) collects these contributions in registry order. Managed contributions can observe session events, provide a hook, and define adoption and close callbacks. Observers run inside the session actor and must only send and return. Resource close callbacks must be idempotent.

## Daemon contributions

The same `Plugin` type declares provider and model catalogs, login, services, startup, migrations, settings, cleanup, and state transfer. `ServicePlugin` defines an admission policy and a body limit for its routes. `MigrationPlugin` distinguishes schema migrations from data migrations. `CleanPlugin` runs for installed extensions when a session is deleted, including extensions that are disabled. See [extension.gleam](../src/albedo/harness/extension.gleam).

Startup callbacks run after the schema transaction commits. The host does not roll back an earlier successful startup if a later startup or dependency check fails. Extensions own the lifetime of long-lived startup resources.

## HTTP services

`ServicePlugin` serves routes below `/extensions/<name>/` while the extension is enabled globally. Session selection does not control these routes. The [daemon ingress](../src/albedo/daemon/server.gleam) applies the service's admission policy before calling its handler.

[`service.json(body_limit, handle)`](../src/albedo/harness/extension/service.gleam) supplies daemon-token authentication and a fixed body limit. Its handler receives the daemon, path segments below the mount, and a buffered `Request(BitArray)`. It returns a response or `http_api.Failure`. The adapter renders failures as problem responses and rejects negotiation that selects an event stream with `406 not_acceptable`.

Route dispatch, query and body decoding, and domain error mapping remain extension-owned. Services that stream, serve non-JSON content, or need different admission policies use [`extension.Service`](../src/albedo/harness/extension.gleam) directly. See [Expose a JSON service](../docs/extensions.md#expose-a-json-service) for registration steps.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Extensions](extensions.md)
- [Commands](commands.md)
