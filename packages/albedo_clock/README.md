# albedo_clock

`albedo_clock` reads wall and monotonic clocks and provides date formatting and
scaled timers. The package exports these helpers:

- [`albedo_clock`](src/albedo_clock.gleam) exports `system_ms`,
  `system_seconds`, `monotonic_ms`, and `monotonic_us` with explicit units.
- `send_after` and `sleep` apply the VM timer scale set by `set_scale` through
  `delay_ms`.
- `local_parts`, `utc_iso`, `format_rfc3339`, and `parse_rfc3339` convert
  timestamps and calendar text.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
