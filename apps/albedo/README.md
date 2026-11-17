# Albedo daemon

The Albedo daemon runs coding sessions, model turns, Python kernels, persistent
storage, and extension composition.

- [`albedo.main`](src/albedo.gleam) installs host resources and starts the
  daemon or dispatches storage CLI arguments.
- [`lifecycle/server`](src/albedo/lifecycle/server.gleam) exposes the daemon
  HTTP API. [OpenAPI](../../docs/openapi.yaml) owns route and wire definitions.
- [`session`](src/albedo/session.gleam) coordinates session work.
  [`runtime`](src/albedo/runtime) owns preparation and kernel lifetime, and
  [`model_loop`](src/albedo/model_loop) executes model and tool steps.
- [`composition/extensions`](src/albedo/composition/extensions.gleam) installs
  extension declarations and defaults. The
  [SDK](../../packages/albedo_sdk/README.md) defines their host contracts.
- [`storage`](src/albedo/storage) owns core tables and migrations. These
  application modules are internal to the daemon.

See [the runtime reference](../../robot-docs/runtime.md).
