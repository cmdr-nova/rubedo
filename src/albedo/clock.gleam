//// Wall timestamps and elapsed-time deadlines use distinct clocks.

import albedo/harness/sdk/protect
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process
import gleam/int
import gleam/result
import gleam/string

type Unit {
  Microsecond
  Millisecond
  Second
}

@external(erlang, "erlang", "system_time")
fn system_time(unit: Unit) -> Int

@external(erlang, "erlang", "monotonic_time")
fn monotonic_time(unit: Unit) -> Int

@external(erlang, "os", "system_time")
fn os_system_time(unit: Unit) -> Int

pub fn system_ms() -> Int {
  system_time(Millisecond)
}

pub fn system_seconds() -> Int {
  system_time(Second)
}

pub fn monotonic_ms() -> Int {
  monotonic_time(Millisecond)
}

/// Elapsed time at microsecond resolution, for measurements.
pub fn monotonic_us() -> Int {
  monotonic_time(Microsecond)
}

/// Codex cache freshness retains its OS-clock source.
pub fn os_system_ms() -> Int {
  os_system_time(Millisecond)
}

/// A timer's delay: `milliseconds`, divided by `ALBEDO_TEST_TIME_SCALE` when a
/// test daemon sets it (robot-docs/runtime.md). Every daemon timer and wait
/// goes through this.
pub fn delay_ms(milliseconds: Int) -> Int {
  case milliseconds <= 0 {
    True -> milliseconds
    False ->
      case time_scale() {
        1 -> milliseconds
        scale -> int.max(1, milliseconds / scale)
      }
  }
}

/// The persistent term that holds the scale, `{albedo_clock, scale}`. Tests
/// set it directly to speed up a running daemon's timers.
type ScaleKey {
  AlbedoClock(ScaleField)
}

type ScaleField {
  Scale
}

/// The test time scale, read from the environment once per VM. 0 marks a
/// scale not yet read.
fn time_scale() -> Int {
  let key = AlbedoClock(Scale)
  case persistent_term_get(key, 0) {
    0 -> {
      let configured =
        getenv(charlist.from_string("ALBEDO_TEST_TIME_SCALE"), [])
        |> charlist.to_string
        |> int.parse
      let scale = case configured {
        Ok(value) if value > 1 -> value
        _ -> 1
      }
      persistent_term_put(key, scale)
      scale
    }
    scale -> scale
  }
}

@external(erlang, "persistent_term", "get")
fn persistent_term_get(key: ScaleKey, default: Int) -> Int

@external(erlang, "persistent_term", "put")
fn persistent_term_put(key: ScaleKey, value: Int) -> Nil

@external(erlang, "os", "getenv")
fn getenv(name: Charlist, default: List(Int)) -> Charlist

pub fn send_after(
  subject: process.Subject(message),
  milliseconds: Int,
  message: message,
) -> process.Timer {
  process.send_after(subject, delay_ms(milliseconds), message)
}

pub fn sleep(milliseconds: Int) -> Nil {
  process.sleep(delay_ms(milliseconds))
}

/// Local calendar fields for a system timestamp in milliseconds.
pub type LocalParts {
  LocalParts(
    date: #(Int, Int, Int),
    time: #(Int, Int, Int),
    weekday: Int,
    offset_minutes: Int,
  )
}

pub fn local_parts(milliseconds: Int) -> LocalParts {
  let local = system_time_to_local_time(milliseconds, Millisecond)
  let utc = system_time_to_universal_time(milliseconds, Millisecond)
  let offset =
    {
      datetime_to_gregorian_seconds(local) - datetime_to_gregorian_seconds(utc)
    }
    / 60
  LocalParts(local.0, local.1, day_of_the_week(local.0), offset)
}

pub fn utc_parts(seconds: Int) -> DateTime {
  system_time_to_universal_time(seconds, Second)
}

type DateTime =
  #(#(Int, Int, Int), #(Int, Int, Int))

@external(erlang, "calendar", "system_time_to_local_time")
fn system_time_to_local_time(time: Int, unit: Unit) -> DateTime

@external(erlang, "calendar", "system_time_to_universal_time")
fn system_time_to_universal_time(time: Int, unit: Unit) -> DateTime

@external(erlang, "calendar", "datetime_to_gregorian_seconds")
fn datetime_to_gregorian_seconds(datetime: DateTime) -> Int

@external(erlang, "calendar", "day_of_the_week")
fn day_of_the_week(date: #(Int, Int, Int)) -> Int

/// Milliseconds since the epoch for an RFC 3339 timestamp, or `Error(Nil)`
/// for text `calendar` refuses.
pub fn parse_rfc3339(text: String) -> Result(Int, Nil) {
  protect.rescue(fn() {
    rfc3339_to_system_time(charlist.from_string(text), [Unit(Millisecond)])
  })
  |> result.replace_error(Nil)
}

type TimeOption {
  /// `{unit, Unit}`.
  Unit(Unit)
}

@external(erlang, "calendar", "rfc3339_to_system_time")
fn rfc3339_to_system_time(text: Charlist, options: List(TimeOption)) -> Int

/// System timestamp in milliseconds formatted as UTC ISO-8601
/// (`YYYY-MM-DDTHH:MM:SSZ`).
pub fn utc_iso(milliseconds: Int) -> String {
  let #(#(year, month, day), #(hour, minute, second)) =
    utc_parts(int.max(0, milliseconds) / 1000)
  pad(year, 4)
  <> "-"
  <> pad(month, 2)
  <> "-"
  <> pad(day, 2)
  <> "T"
  <> pad(hour, 2)
  <> ":"
  <> pad(minute, 2)
  <> ":"
  <> pad(second, 2)
  <> "Z"
}

fn pad(value: Int, width: Int) -> String {
  value
  |> int.to_string
  |> string.pad_start(to: width, with: "0")
}
