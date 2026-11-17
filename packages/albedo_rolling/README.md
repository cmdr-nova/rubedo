# albedo_rolling

`albedo_rolling` implements a summary, recap, and recent-tail projection over
saved transcripts. This is an internal shared extension library.

- [`albedo_rolling`](src/albedo_rolling.gleam) exposes `Config`,
  `validate_config`, and `config_section` for strategy settings.
- `strategy` accepts a settings resolver and returns a compaction strategy.
  `with_settings` uses the saved settings.
- `owner` and `initialise` declare and create rolling projection storage. The
  [rolling extension](../../extensions/rolling/README.md) registers its
  lifecycle.

See [the compaction reference](../../robot-docs/compaction.md).
