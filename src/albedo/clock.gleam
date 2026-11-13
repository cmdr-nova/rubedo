//// Wall timestamps and elapsed-time deadlines use distinct clocks.

import gleam/erlang/process
import gleam/int
import gleam/string

type Unit {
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

/// Codex cache freshness retains its OS-clock source.
pub fn os_system_ms() -> Int {
  os_system_time(Millisecond)
}

/// A timer's delay: `milliseconds`, divided by `ALBEDO_TEST_TIME_SCALE` when a
/// test daemon sets it. Every daemon timer and wait goes through this.
@external(erlang, "albedo_clock", "delay")
pub fn delay_ms(milliseconds: Int) -> Int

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

@external(erlang, "albedo_clock", "local_parts")
pub fn local_parts(milliseconds: Int) -> LocalParts

@external(erlang, "albedo_clock", "utc_parts")
pub fn utc_parts(seconds: Int) -> #(#(Int, Int, Int), #(Int, Int, Int))

@external(erlang, "albedo_clock", "parse_rfc3339")
pub fn parse_rfc3339(text: String) -> Result(Int, Nil)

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
