//// Calendar and stamp edge cases need fixed instants and separate timezone VMs.
//// These bytes appear in cached memory prefixes and message metadata.

import albedo/harness/extensions/discord/ingest
import albedo/harness/extensions/lcm/graph
import albedo_clock
import gleam/option.{None, Some}

@external(erlang, "albedo_sdk_c_test_support", "zone")
fn zone(name: String, function: String) -> Nil

pub fn stamps_match_native_timezone_vectors_test() -> Nil {
  zone("America/New_York", "new_york")
  zone("Asia/Kathmandu", "kathmandu")
  zone("UTC", "utc")
  zone("America/St_Johns", "newfoundland")
}

pub fn new_york() -> Nil {
  assert ingest.local_stamp(Some("2026-02-30T00:00:00Z"), 1_767_225_600_000)
    == "Mar 1 2026 7:00pm UTC-5"
  assert graph.stamp(1_772_953_140_000) == "Sun Mar 8 2026, 1:59am UTC-5"
  assert graph.stamp(1_772_953_200_000) == "Sun Mar 8 2026, 3:00am UTC-4"
  assert graph.stamp(1_793_512_740_000) == "Sun Nov 1 2026, 1:59am UTC-4"
  assert graph.stamp(1_793_512_800_000) == "Sun Nov 1 2026, 1:00am UTC-5"
  assert graph.stamp(1_767_243_600_000) == "Thu Jan 1 2026, 12:00am UTC-5"
  assert graph.stamp(1_767_286_800_000) == "Thu Jan 1 2026, 12:00pm UTC-5"
  assert ingest.local_stamp(Some("2026-03-08T06:59:00Z"), 1_798_822_800_000)
    == "Mar 8 2026 1:59am UTC-5"
  assert ingest.local_stamp(Some("2026-03-08T07:00:00Z"), 1_798_822_800_000)
    == "Mar 8 2026 3:00am UTC-4"
  assert ingest.local_stamp(Some("2026-11-01T05:59:00Z"), 1_798_822_800_000)
    == "Nov 1 2026 1:59am UTC-4"
  assert ingest.local_stamp(Some("2026-11-01T06:00:00Z"), 1_798_822_800_000)
    == "Nov 1 2026 1:00am UTC-5"
  assert ingest.local_stamp(Some("2026-01-01T05:00:00Z"), 1_767_286_800_000)
    == "12:00am UTC-5"
  assert ingest.local_stamp(None, 1_767_286_800_000) == "12:00pm UTC-5"
  assert ingest.local_stamp(Some("malformed"), 1_767_286_800_000)
    == "12:00pm UTC-5"
  assert ingest.local_stamp(Some("2025-12-31T17:00:00Z"), 1_767_286_800_000)
    == "Dec 31 2025 12:00pm UTC-5"
  assert ingest.local_stamp(Some("2026-01-02T17:00:00Z"), 1_767_286_800_000)
    == "Jan 2 12:00pm UTC-5"
}

pub fn kathmandu() -> Nil {
  assert graph.stamp(1_767_225_600_000) == "Thu Jan 1 2026, 5:45am UTC+5:45"
  assert ingest.local_stamp(Some("2026-01-01T00:00:00Z"), 1_767_225_600_000)
    == "5:45am UTC+5:45"
}

pub fn utc() -> Nil {
  assert graph.stamp(1_767_225_600_000) == "Thu Jan 1 2026, 12:00am UTC"
  assert ingest.local_stamp(None, 1_767_225_600_000) == "12:00am UTC"
}

pub fn rfc3339_parser_rejects_malformed_input_test() -> Nil {
  assert albedo_clock.parse_rfc3339("2026-01-01T00:00:00Z")
    == Ok(1_767_225_600_000)
  assert albedo_clock.parse_rfc3339("2026-01-01T05:45:00.123+05:45")
    == Ok(1_767_225_600_123)
  assert albedo_clock.parse_rfc3339("") == Error(Nil)
  assert albedo_clock.parse_rfc3339("malformed") == Error(Nil)
  assert albedo_clock.parse_rfc3339("2026-99-01T00:00:00Z")
    == Ok(2_026_166_400_000)
  assert albedo_clock.parse_rfc3339("2026-02-30T00:00:00Z")
    == Ok(1_772_409_600_000)
  assert albedo_clock.utc_parts(1_767_225_600) == #(#(2026, 1, 1), #(0, 0, 0))
}

pub fn newfoundland() -> Nil {
  assert graph.stamp(1_767_225_600_000) == "Wed Dec 31 2025, 8:30pm UTC-3:30"
}
