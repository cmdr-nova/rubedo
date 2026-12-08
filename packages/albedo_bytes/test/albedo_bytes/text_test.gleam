//// Native text boundaries must retain conversion failures.

import albedo_bytes/text
import gleam/dynamic
import gleam/option.{None, Some}

pub fn unicode_conversion_distinguishes_partial_text_from_invalid_terms_test() -> Nil {
  assert text.from_characters(dynamic.list([dynamic.int(233)])) == Ok(Some("é"))
  assert text.from_characters(dynamic.bit_array(<<"é":utf8>>)) == Ok(Some("é"))
  assert text.from_characters(dynamic.bit_array(<<0xC3>>)) == Ok(None)
  assert text.from_characters(dynamic.list([dynamic.int(55_296)])) == Ok(None)
  assert text.from_characters(dynamic.int(1)) == Error(Nil)
  assert text.to_string(dynamic.list([dynamic.int(233)])) == Ok("é")
  assert text.to_string(dynamic.bit_array(<<"é":utf8>>)) == Ok("é")
  assert text.to_string(dynamic.bit_array(<<0xC3>>)) == Error(Nil)
  assert text.to_string(dynamic.list([dynamic.int(55_296)])) == Error(Nil)
  assert text.to_string(dynamic.int(1)) == Error(Nil)
}
