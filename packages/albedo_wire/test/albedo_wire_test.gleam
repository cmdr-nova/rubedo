//// The bounded decoders refuse exactly what docs/openapi.yaml forbids:
//// an unknown property of a closed object, and strings, integers, and lists
//// outside their bounds.

import albedo_property
import albedo_wire
import gleam/bit_array
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleeunit
import qcheck.{type Generator}

pub fn main() -> Nil {
  gleeunit.main()
}

fn limit() -> Generator(Option(Int)) {
  qcheck.option_from(qcheck.bounded_int(0, 6))
}

fn within(count: Int, minimum: Int, maximum: Option(Int)) -> Bool {
  count >= minimum
  && case maximum {
    None -> True
    Some(maximum) -> count <= maximum
  }
}

pub fn text_bounds_count_scalars_and_bytes_test() -> Nil {
  let text =
    qcheck.generic_string(
      qcheck.codepoint_from_strings("a", ["é", "€", "𝄞"]),
      qcheck.bounded_int(0, 6),
    )
  use #(value, #(min_length, max_length), #(min_bytes, max_bytes)) <- albedo_property.run(
    300,
    qcheck.tuple3(
      text,
      qcheck.tuple2(qcheck.bounded_int(0, 6), limit()),
      qcheck.tuple2(
        qcheck.bounded_int(0, 12),
        qcheck.option_from(qcheck.bounded_int(0, 24)),
      ),
    ),
  )
  let scalars = list.length(string.to_utf_codepoints(value))
  let bytes = bit_array.byte_size(bit_array.from_string(value))
  let decoded =
    decode.run(
      dynamic.string(value),
      albedo_wire.text(min_length:, max_length:, min_bytes:, max_bytes:),
    )
  assert { decoded == Ok(value) }
    == {
      within(scalars, min_length, max_length)
      && within(bytes, min_bytes, max_bytes)
    }
  let shorthand = option.unwrap(max_length, 0)
  assert {
      decode.run(dynamic.string(value), albedo_wire.text_max(shorthand))
      == Ok(value)
    }
    == { scalars <= shorthand }
}

pub fn integer_and_list_bounds_test() -> Nil {
  use #(count, minimum, maximum) <- albedo_property.run(
    300,
    qcheck.tuple3(qcheck.bounded_int(0, 6), qcheck.bounded_int(0, 6), limit()),
  )
  let ints =
    decode.run(
      dynamic.int(count),
      albedo_wire.integer(minimum: Some(minimum), maximum:),
    )
  assert { ints == Ok(count) } == within(count, minimum, maximum)
  let items = list.repeat(dynamic.int(0), count)
  let decoded =
    decode.run(
      dynamic.list(items),
      albedo_wire.list_of(decode.int, min_items: minimum, max_items: maximum),
    )
  assert { decoded == Ok(list.repeat(0, count)) }
    == within(count, minimum, maximum)
}

pub fn closed_objects_refuse_unknown_properties_test() -> Nil {
  let names = qcheck.generic_list(albedo_key(), qcheck.bounded_int(0, 4))
  use #(known, sent) <- albedo_property.run(300, qcheck.tuple2(names, names))
  let object =
    dynamic.properties(
      list.map(sent, fn(key) { #(dynamic.string(key), dynamic.int(1)) }),
    )
  let decoded =
    decode.run(object, albedo_wire.closed(known, decode.success(Nil)))
  assert { decoded == Ok(Nil) }
    == list.all(sent, fn(key) { list.contains(known, key) })
}

fn albedo_key() -> Generator(String) {
  qcheck.from_generators(qcheck.return("a"), [
    qcheck.return("b"),
    qcheck.return("c"),
    qcheck.return("é"),
  ])
}

pub fn tuple_decoders_check_shape_and_bounds_test() -> Nil {
  use #(count, max_rest) <- albedo_property.run(
    200,
    qcheck.tuple2(qcheck.bounded_int(0, 6), limit()),
  )
  let values = list.repeat(1, count)
  let raw = dynamic.list(list.map(values, dynamic.int))
  let pair = decode.run(raw, albedo_wire.pair(decode.int, decode.int))
  assert { pair == Ok(#(1, 1)) } == { count == 2 }
  let head_rest =
    decode.run(
      raw,
      albedo_wire.head_and_rest(decode.int, decode.int, max_rest:),
    )
  let expected_ok =
    count >= 1
    && case max_rest {
      None -> True
      Some(cap) -> count - 1 <= cap
    }
  assert { head_rest == Ok(#(1, list.drop(values, 1))) } == expected_ok
}

pub fn patch_and_constant_codecs_match_wire_contract_test() -> Nil {
  let patch_gen =
    qcheck.from_generators(qcheck.return(albedo_wire.Keep), [
      qcheck.return(albedo_wire.Clear),
      qcheck.map(qcheck.bounded_int(-10, 10), albedo_wire.Set),
    ])
  use #(field, expected, actual) <- albedo_property.run(
    200,
    qcheck.tuple3(
      patch_gen,
      qcheck.bounded_int(-3, 3),
      qcheck.bounded_int(-3, 3),
    ),
  )
  let encoded =
    albedo_wire.object([albedo_wire.patch("v", field, json.int)])
    |> json.to_string
  let patch_decoder = {
    use parsed <- decode.optional_field(
      "v",
      albedo_wire.Keep,
      albedo_wire.patch_decoder(decode.int),
    )
    decode.success(parsed)
  }
  assert json.parse(encoded, patch_decoder) == Ok(field)
  let const_ok =
    decode.run(dynamic.int(actual), albedo_wire.constant_int(expected))
  assert { const_ok == Ok(Nil) } == { actual == expected }
  assert json.parse(
      json.to_string(albedo_wire.encode_null(Nil)),
      albedo_wire.null(),
    )
    == Ok(Nil)
}
