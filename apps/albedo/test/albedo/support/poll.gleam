//// Shared polling helpers for asynchronous test assertions in `apps/albedo/test`.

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
  until_deadline(albedo_clock.monotonic_ms() + timeout_ms, interval_ms, probe)
}

/// Polls `probe` every `interval_ms` until it returns `Ok(value)` or
/// `albedo_clock.monotonic_ms()` reaches `deadline`.
pub fn until_deadline(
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
          // nolint: albedo_test_sleep -- Shared test polling helper for async state convergence.
          process.sleep(int.min(interval_ms, int.max(1, remaining)))
          until_deadline(deadline, interval_ms, probe)
        }
      }
  }
}

/// Polls `check` every `interval_ms` until it returns `True` or `deadline`
/// elapses.
pub fn eventually_by(
  deadline: Int,
  interval_ms: Int,
  check: fn() -> Bool,
) -> Bool {
  case
    until_deadline(deadline, interval_ms, fn() {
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

/// Polls `check` every `interval_ms` until it returns `True` or `timeout_ms`
/// elapses.
pub fn eventually(
  timeout_ms: Int,
  interval_ms: Int,
  check: fn() -> Bool,
) -> Bool {
  eventually_by(albedo_clock.monotonic_ms() + timeout_ms, interval_ms, check)
}

/// Polls `probe` every `interval_ms` until `check` succeeds or `deadline`
/// elapses, returning the last probed value either way.
pub fn settle_by(
  deadline: Int,
  interval_ms: Int,
  probe: fn() -> a,
  check: fn(a) -> Bool,
) -> a {
  case
    until_deadline(deadline, interval_ms, fn() {
      let value = probe()
      case check(value) {
        True -> Ok(value)
        False -> Error(Nil)
      }
    })
  {
    Ok(found) -> found
    Error(Nil) -> probe()
  }
}

/// Polls `probe` every `interval_ms` until `check` succeeds or `timeout_ms`
/// elapses, returning the last probed value either way.
pub fn settle(
  timeout_ms: Int,
  interval_ms: Int,
  probe: fn() -> a,
  check: fn(a) -> Bool,
) -> a {
  settle_by(albedo_clock.monotonic_ms() + timeout_ms, interval_ms, probe, check)
}
