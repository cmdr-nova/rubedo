//// Native text boundaries must retain conversion failures and reject partial
//// UTF-8 captures. E2E providers cannot supply arbitrary native patterns or
//// exercise the conversion API directly.

import albedo/harness/sdk/text
import gleam/dynamic
import gleam/option.{None, Some}

pub fn unicode_conversion_distinguishes_partial_text_from_invalid_terms_test() -> Nil {
  assert text.from_characters(dynamic.list([dynamic.int(233)])) == Ok(Some("é"))
  assert text.from_characters(dynamic.list([dynamic.int(55_296)])) == Ok(None)
  assert text.from_characters(dynamic.int(1)) == Error(Nil)
}

pub fn captures_preserve_groups_without_exposing_invalid_strings_test() -> Nil {
  assert text.captures("noise 1.5h 20ms", "([0-9]+(?:\\.[0-9]+)?)(ms|h|m|s)")
    == Ok([["1.5", "h"], ["20", "ms"]])
  assert text.captures("none", "([0-9]+)") == Ok([])
  assert text.captures("value", "(") == Error(Nil)
  assert text.captures("é", "(.)") == Error(Nil)
  assert text.captures("é", "(é)") == Ok([["é"]])
}
