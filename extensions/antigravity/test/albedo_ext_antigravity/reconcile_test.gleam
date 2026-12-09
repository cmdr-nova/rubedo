//// How a quota report updates an Antigravity account's limit marks. The
//// defects: a mark kept after it ended, a full meter left selectable before
//// its reset, a reading with room extending a mark, a meter the report did not
//// mention losing its mark, and a second identical report changing the
//// result. `reconcile_marks` is the pure policy the heal applies.

import albedo_bytes/ids
import albedo_clock
import albedo_ext_antigravity/accounts
import albedo_file
import albedo_property
import albedo_sdk/usage_feed
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import qcheck.{type Generator}

const now = 1000

type Reading =
  #(String, Option(Float), Option(Int))

type Case {
  Case(marks: Dict(String, Int), global: Option(Int), readings: List(Reading))
}

pub fn a_report_updates_marks_without_extending_or_dropping_live_ones_test() -> Nil {
  use Case(marks:, global:, readings:) <- albedo_property.run(400, case_())
  let #(remove_global, out) =
    accounts.reconcile_marks(raw(marks, global), readings, now)
  assert remove_global == option.is_some(global)
  dict.each(out, fn(meter, until) {
    assert until > now as { meter <> " keeps a mark that has ended" }
  })
  check_unreported_marks(marks, out, readings)
  check_meter_readings(readings, marks, global, out)
  assert accounts.reconcile_marks(raw(out, None), readings, now)
    == #(False, out)
    as "a second identical report changes the marks"
}

fn check_unreported_marks(
  marks: Dict(String, Int),
  out: Dict(String, Int),
  readings: List(Reading),
) -> Nil {
  let reported = list.map(readings, fn(reading) { reading.0 })
  dict.each(marks, fn(meter, until) {
    case list.contains(reported, meter) {
      True -> Nil
      False -> {
        let expected = case until > now {
          True -> Ok(until)
          False -> Error(Nil)
        }
        assert dict.get(out, meter) == expected
          as { meter <> " was not reported, so its live mark stays" }
      }
    }
  })
}

fn check_meter_readings(
  readings: List(Reading),
  marks: Dict(String, Int),
  global: Option(Int),
  out: Dict(String, Int),
) -> Nil {
  list.each(readings, fn(reading) {
    let #(meter, used, reset) = reading
    case used, reset {
      Some(used), Some(reset) if used >=. 100.0 && reset > now -> {
        assert dict.get(out, meter) == Ok(reset)
          as { meter <> " is full until its reset" }
      }
      Some(used), _ if used <. 100.0 -> {
        let before =
          int.max(dict.get(marks, meter) |> result_or(0), case global, reset {
            Some(global), Some(reset) if global == reset -> global
            _, _ -> 0
          })
        assert dict.get(out, meter) |> result_or(0) <= before
          as { meter <> " has room, so its mark must not grow" }
      }
      _, _ -> Nil
    }
  })
}

/// A legacy mark the report has no meter for is removed: the report is newer
/// than the mark and quota.md states it. A matching meter takes it over.
pub fn a_legacy_mark_moves_to_the_meter_whose_reset_it_matches_test() -> Nil {
  assert accounts.reconcile_marks(
      raw(dict.new(), Some(2000)),
      [
        #("claude", Some(100.0), Some(2000)),
        #("gemini", Some(10.0), Some(1500)),
      ],
      now,
    )
    == #(True, dict.from_list([#("claude", 2000)]))
  assert accounts.reconcile_marks(raw(dict.new(), Some(2000)), [], now)
    == #(True, dict.new())
}

fn case_() -> Generator(Case) {
  qcheck.map3(
    qcheck.generic_list(
      qcheck.tuple2(meter(), time()),
      qcheck.bounded_int(0, 4),
    ),
    qcheck.option_from(time()),
    qcheck.generic_list(
      qcheck.tuple3(
        meter(),
        qcheck.option_from(used()),
        qcheck.option_from(time()),
      ),
      qcheck.bounded_int(0, 4),
    ),
    fn(marks, global, readings) {
      // A report names each meter once.
      let readings =
        list.fold(readings, [], fn(kept: List(Reading), reading: Reading) {
          case list.any(kept, fn(other: Reading) { other.0 == reading.0 }) {
            True -> kept
            False -> [reading, ..kept]
          }
        })
      Case(dict.from_list(marks), global, readings)
    },
  )
}

fn meter() -> Generator(String) {
  qcheck.from_generators(qcheck.return("claude"), [
    qcheck.return("gemini"),
    qcheck.return("gpt-oss"),
    qcheck.return("other"),
  ])
}

/// Before, at, and after `now`, so marks end, match resets, and collide.
fn time() -> Generator(Int) {
  qcheck.from_generators(qcheck.return(0), [
    qcheck.return(500),
    qcheck.return(now),
    qcheck.return(1500),
    qcheck.return(2000),
  ])
}

fn used() -> Generator(Float) {
  qcheck.from_generators(qcheck.return(0.0), [
    qcheck.return(50.0),
    qcheck.return(99.9),
    qcheck.return(100.0),
    qcheck.return(120.0),
  ])
}

fn raw(marks: Dict(String, Int), global: Option(Int)) -> Dynamic {
  let fields = [
    #(
      "limitedMeters",
      json.object(
        dict.to_list(marks)
        |> list.map(fn(entry) { #(entry.0, json.int(entry.1)) }),
      ),
    ),
    ..case global {
      Some(until) -> [#("limitedUntil", json.int(until))]
      None -> []
    }
  ]
  let assert Ok(value) =
    json.parse(json.to_string(json.object(fields)), decode.dynamic)
  value
}

fn result_or(result: Result(Int, Nil), default: Int) -> Int {
  case result {
    Ok(value) -> value
    Error(Nil) -> default
  }
}

pub fn heal_leaves_creds_untouched_when_limited_meters_is_malformed_test() -> Nil {
  let home = "/tmp/albedo-antigravity-heal-" <> ids.random_hex(16)
  assert albedo_file.ensure_directory(home) == Ok(Nil)
  let creds_path = albedo_file.join(home, "creds.json")
  let future_reset = albedo_clock.system_ms() + 600_000
  let limits = [
    usage_feed.Limit(
      id: "claude",
      label: "Claude",
      used_percent: Some(100.0),
      window_label: None,
      window_seconds: None,
      resets_at: Some(future_reset),
      scope: None,
      status: "limited",
    ),
  ]

  // First verify a valid matching entry is healed and updates creds.json.
  let valid_raw =
    "{\"accounts\":{\"google-antigravity\":[{\"type\":\"oauth\",\"access\":\"a\",\"refresh\":\"r\",\"expires\":1,\"projectId\":\"p\",\"email\":\"ana@example.com\",\"limitedUntil\":"
    <> int.to_string(future_reset)
    <> "}]}}"
  assert albedo_file.write(creds_path, <<valid_raw:utf8>>) == Ok(Nil)
  accounts.heal(home, "ana@example.com", limits)
  let assert Ok(healed_bytes) = albedo_file.read(creds_path)
  assert healed_bytes != <<valid_raw:utf8>>

  // Malformed limitedMeters (array, string, or mixed with an earlier valid
  // matching account) must abort without panicking or rewriting creds.json.
  let malformed_cases = [
    "{\"accounts\":{\"google-antigravity\":{\"type\":\"oauth\",\"access\":\"a\",\"refresh\":\"r\",\"expires\":1,\"projectId\":\"p\",\"email\":\"ana@example.com\",\"limitedMeters\":[]}}}",
    "{\"accounts\":{\"google-antigravity\":{\"type\":\"oauth\",\"access\":\"a\",\"refresh\":\"r\",\"expires\":1,\"projectId\":\"p\",\"email\":\"ana@example.com\",\"limitedMeters\":\"bad\"}}}",
    "{\"accounts\":{\"google-antigravity\":[{\"type\":\"oauth\",\"access\":\"a\",\"refresh\":\"r1\",\"expires\":1,\"projectId\":\"p\",\"email\":\"ana@example.com\",\"limitedUntil\":"
      <> int.to_string(future_reset)
      <> "},{\"type\":\"oauth\",\"access\":\"a\",\"refresh\":\"r2\",\"expires\":1,\"projectId\":\"p\",\"email\":\"ana@example.com\",\"limitedMeters\":[]}]}}",
  ]
  list.each(malformed_cases, fn(raw_json) {
    let raw_bytes = bit_array.from_string(raw_json)
    assert albedo_file.write(creds_path, raw_bytes) == Ok(Nil)
    accounts.heal(home, "ana@example.com", limits)
    assert albedo_file.read(creds_path) == Ok(raw_bytes)
  })

  let _ = albedo_file.delete_tree(home)
  Nil
}
