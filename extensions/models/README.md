# albedo_ext_models

`albedo_ext_models` registers models.dev metadata and catalog settings with the
daemon.

- [`extension`](src/albedo_ext_models.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_models/extension.gleam) contributes model
  lookup, listing, reload, and API-key environment-name lookup.
- The [albedo_models_dev library](../../packages/albedo_models_dev/README.md)
  owns catalog reads, caching, and refresh.
- The initialization callback starts a background catalog refresh.

See [the models reference](../../robot-docs/models.md).
