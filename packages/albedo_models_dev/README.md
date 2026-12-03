# albedo_models_dev

`albedo_models_dev` reads and caches models.dev metadata for Albedo. This shared
extension library supplies model limits, supported input types, endpoints, and
API-key environment names through these exports:

- [`albedo_models_dev`](src/albedo_models_dev.gleam) exports `lookup`,
  `lookup_provider`, `list`, and `env_names` for catalog consumers.
- `config_section` declares catalog settings, `refresh` starts a background
  refresh, and `reload` reports the result of an explicit fetch.
- The [models extension](../../extensions/models/README.md) registers these
  functions with the daemon.

See [the models reference](../../robot-docs/models.md).
