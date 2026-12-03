# Models catalog (`albedo_ext_models`)

`"models"` ([`extension.gleam`](src/albedo_ext_models/extension.gleam), on by
default) provides `models.dev` metadata, settings, and background catalog
refresh.

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `SettingsPlugin`, `ModelsPlugin`, `KeyEnvironmentPlugin`

[`albedo_models_dev`](../../packages/albedo_models_dev/README.md) owns catalog
reads, caching, and refresh. Initialization starts a background catalog refresh.

See [models](../../robot-docs/models.md).
