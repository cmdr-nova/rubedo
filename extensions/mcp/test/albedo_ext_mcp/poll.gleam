//// Shared polling helpers for asynchronous tests in `extensions/mcp/test`.

import albedo_clock
import gleam/erlang/process
import gleam/int

/// Polls `probe` every `interval_ms` until it returns `Ok(value)` or `timeout_ms`
/// elapses, returning `Error(Nil)` on timeout.
pub fn until(
  timeout_ms: Int,
  interval_ms: Int,
  probe: fn() -> Result(a, Nil),
) -> Result(a, Nil) {
  let deadline = albedo_clock.monotonic_ms() + timeout_ms
  loop_until(deadline, interval_ms, probe)
}

fn loop_until(
  deadline: Int,
  interval_ms: Int,
  probe: fn() -> Result(a, Nil),
) -> Result(a, Nil) {
  case probe() {
    Ok(value) -> Ok(value)
    Error(Nil) ->
      case albedo_clock.monotonic_ms() >= deadline {
        True -> Error(Nil)
        False -> {
          let remaining = deadline - albedo_clock.monotonic_ms()
          // nolint: albedo_test_sleep -- Shared MCP test polling helper for async state convergence.
          process.sleep(int.min(interval_ms, int.max(1, remaining)))
          loop_until(deadline, interval_ms, probe)
        }
      }
  }
}

/// Polls `check` every `interval_ms` until it returns `True` or `timeout_ms`
/// elapses.
pub fn eventually(
  timeout_ms: Int,
  interval_ms: Int,
  check: fn() -> Bool,
) -> Bool {
  case
    until(timeout_ms, interval_ms, fn() {
      case check() {
        True -> Ok(Nil)
        False -> Error(Nil)
      }
    })
  {
    Ok(Nil) -> True
    Error(Nil) -> False
  }
}
