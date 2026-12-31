# albedo_rolling

`albedo_rolling` implements a summary, recap, and recent-tail projection over
saved transcripts. This package is an internal shared extension library, and
[`albedo_rolling`](src/albedo_rolling.gleam) exports these items:

- `Config`, `validate_config`, and `config_section` declare and validate
  strategy settings.
- `strategy` accepts a settings resolver and returns a compaction strategy,
  while `with_settings` uses the saved settings.
- [`tail`](src/albedo_rolling/tail.gleam) splits and resumes the verbatim tail
  for rolling and snapcompact, including
  [cuts inside a turn](../../robot-docs/compaction.md#strategies).
- `owner` and `initialise` declare and create rolling projection storage, while
  the [rolling extension](../../extensions/rolling/README.md) registers its
  lifecycle.

For an [idle cache fold](../../extensions/warm/README.md#idle-compaction),
[`summarize_eviction`](src/albedo_rolling.gleam) appends the summary task to the
projected conversation. It names the first row kept verbatim. If replay is
unavailable, including for a replacement system prompt, the idle fold skips
rather than switching to standalone summary calls. Ordinary threshold and manual
folds still use the chunked summarizer.

See [the compaction reference](../../robot-docs/compaction.md).
