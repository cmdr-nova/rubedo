# albedo_ext_rolling

`albedo_ext_rolling` registers rolling summary compaction and its storage
lifecycle.

- [`extension`](src/albedo_ext_rolling.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_rolling/extension.gleam) contributes the
  compaction strategy and settings supplied by
  [albedo_rolling](../../packages/albedo_rolling/README.md).
- It also registers a schema migration, transfer adapter, and session cleanup.
- `configured_extension` in the implementation accepts an explicit
  `rolling.Config` for callers that do not read saved settings.

See [the compaction reference](../../robot-docs/compaction.md).
