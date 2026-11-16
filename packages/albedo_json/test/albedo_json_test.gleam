//// Strict decoding is what callers rely on to refuse an ambiguous request,
//// and gleam/json alone accepts both duplicate keys and trailing content.

import albedo_json
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn decode_refuses_duplicate_keys_at_any_depth_test() -> Nil {
  assert albedo_json.decode(<<"{\"a\":1,\"a\":2}">>)
    == Error(albedo_json.DuplicateKey)
  assert albedo_json.decode(<<"[{\"b\":{\"a\":1,\"a\":1}}]">>)
    == Error(albedo_json.DuplicateKey)
  let assert Ok(value) = albedo_json.decode(<<"{\"a\":{\"a\":1},\"b\":[1]}">>)
  assert decode.run(value, decode.at(["a", "a"], decode.int)) == Ok(1)
}

pub fn decode_refuses_trailing_content_but_not_whitespace_test() -> Nil {
  assert albedo_json.decode(<<"{} {}">>) == Error(albedo_json.TrailingContent)
  assert albedo_json.decode(<<"1 x">>) == Error(albedo_json.TrailingContent)
  let assert Ok(value) = albedo_json.decode(<<" \n{\"ok\":true}\r\n\t ">>)
  assert decode.run(value, decode.at(["ok"], decode.bool)) == Ok(True)
}

pub fn decode_refuses_text_that_is_not_json_test() -> Nil {
  assert albedo_json.decode(<<>>) == Error(albedo_json.Invalid)
  assert albedo_json.decode(<<"{\"a\":">>) == Error(albedo_json.Invalid)
  assert albedo_json.decode(<<"nope">>) == Error(albedo_json.Invalid)
}

pub fn encoded_terms_nest_in_gleam_json_test() -> Nil {
  let assert Ok(value) = albedo_json.decode(<<"{\"a\":[1,null,\"é\"]}">>)
  assert albedo_json.encode(value) == "{\"a\":[1,null,\"é\"]}"
  assert json.to_string(
      json.object([#("inner", albedo_json.to_json(dynamic.int(7)))]),
    )
    == "{\"inner\":7}"
}
