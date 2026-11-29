//// The scale divides only timer delays, never a clock reading, and a reset
//// restores real time. UTC formatting and RFC 3339 parsing agree with each
//// other across the epoch and a leap day.

import albedo_clock
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn the_scale_divides_delays_until_it_is_reset_test() -> Nil {
  let assert 1 = albedo_clock.scale()
  let assert 2100 = albedo_clock.delay_ms(2100)
  albedo_clock.set_scale(10)
  let assert 10 = albedo_clock.scale()
  let assert 210 = albedo_clock.delay_ms(2100)
  // A short delay stays a delay, and no delay stays none.
  let assert 1 = albedo_clock.delay_ms(5)
  let assert 0 = albedo_clock.delay_ms(0)
  albedo_clock.set_scale(1)
  let assert 1 = albedo_clock.scale()
  let assert 2100 = albedo_clock.delay_ms(2100)
  albedo_clock.set_scale(-3)
  let assert 1 = albedo_clock.scale()
  Nil
}

pub fn utc_text_and_rfc3339_round_trip_test() -> Nil {
  let assert "1970-01-01T00:00:00Z" = albedo_clock.utc_iso(0)
  let assert "1970-01-01T00:00:00Z" = albedo_clock.utc_iso(-5)
  let assert "2024-02-29T23:59:59Z" = albedo_clock.utc_iso(1_709_251_199_000)
  let assert Ok(1_709_251_199_000) =
    albedo_clock.parse_rfc3339("2024-02-29T23:59:59Z")
  let assert Error(Nil) = albedo_clock.parse_rfc3339("yesterday")
  let assert "2024-02-29T23:59:59.250Z" =
    albedo_clock.format_rfc3339(1_709_251_199_250)
  let assert Ok(1_709_251_199_250) =
    albedo_clock.parse_rfc3339(albedo_clock.format_rfc3339(1_709_251_199_250))
  let assert "1970-01-01T00:00:00.000Z" = albedo_clock.format_rfc3339(-5)
  Nil
}

/// Malformed text is refused, and an out-of-range field rolls over as the
/// calendar does rather than failing.
pub fn rfc3339_parsing_refuses_malformed_text_test() -> Nil {
  let assert Ok(1_767_225_600_000) =
    albedo_clock.parse_rfc3339("2026-01-01T00:00:00Z")
  let assert Ok(1_767_225_600_123) =
    albedo_clock.parse_rfc3339("2026-01-01T05:45:00.123+05:45")
  let assert Error(Nil) = albedo_clock.parse_rfc3339("")
  let assert Error(Nil) = albedo_clock.parse_rfc3339("malformed")
  let assert Ok(2_026_166_400_000) =
    albedo_clock.parse_rfc3339("2026-99-01T00:00:00Z")
  let assert Ok(1_772_409_600_000) =
    albedo_clock.parse_rfc3339("2026-02-30T00:00:00Z")
  let assert #(#(2026, 1, 1), #(0, 0, 0)) =
    albedo_clock.utc_parts(1_767_225_600)
  Nil
}
