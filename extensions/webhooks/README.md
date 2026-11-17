# albedo_ext_webhooks

`albedo_ext_webhooks` receives signed webhook payloads for persistent sessions
and exposes webhook management.

- [`extension`](src/albedo_ext_webhooks.gleam) returns the extension
  declaration.
- The [Python binding](../../python/albedo_plugins/webhooks.py) exposes listing,
  delivery reads, creation, secret rotation, configuration, enablement, and
  deletion.
- [`service`](src/albedo_ext_webhooks/service.gleam) serves management
  resources. [`extension.gleam`](src/albedo_ext_webhooks/extension.gleam)
  prepares `/webhooks` and kernel routes using the host's live intake-port
  callback.
- [`ledger`](src/albedo_ext_webhooks/ledger.gleam) owns webhook state and inbox
  delivery. The transfer adapter carries webhook bindings during session moves.

See [the webhooks reference](../../robot-docs/webhooks.md).
