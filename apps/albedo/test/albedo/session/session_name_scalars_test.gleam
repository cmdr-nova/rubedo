//// Session names are cut by Unicode scalars, so a run of combining marks is
//// kept whole up to the limit rather than dropped as one grapheme.

import albedo/session/session_configuration
import albedo_bytes/scalars
import gleam/option.{Some}
import gleam/string
import gleeunit/should

pub fn names_mask_controls_and_limit_scalars_without_splitting_marks_test() -> Nil {
  session_configuration.clean_name(
    " a\u{0000}\u{0085}\u{00AD}\u{200B}\u{200E}\u{2028}\u{2060}\u{FEFF} b ",
  )
  |> should.equal(Some("a b"))
  let text = "x" <> string.repeat("\u{0301}", 5000)
  let assert Some(clean) = session_configuration.clean_name(text)
  scalars.length(clean) |> should.equal(4096)
  clean |> should.equal("x" <> string.repeat("\u{0301}", 4095))
}
