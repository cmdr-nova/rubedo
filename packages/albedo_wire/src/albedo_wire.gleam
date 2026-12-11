//// The hand-written core that the generated `albedo_wire/*` codecs share:
//// the `Patch` type for merge-patch fields, the object builders the
//// encoders use, and the bounded decoders that enforce what
//// docs/openapi.yaml declares. README.md states the mapping rules.

import albedo_bytes/scalars
import albedo_json
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode.{type Decoder}
import gleam/float
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// A merge-patch field that may be nullable: absent leaves the value as it
/// is, null clears it, and a value replaces it.
pub type Patch(a) {
  /// The field is absent.
  Keep
  /// The field is null.
  Clear
  /// The field holds a value.
  Set(a)
}

/// One property of an encoded object, or none when an optional field is
/// absent.
pub type Property =
  Option(#(String, Json))

/// An object holding the present properties, in order.
pub fn object(properties: List(Property)) -> Json {
  json.object(option.values(properties))
}

/// A property that is always present.
pub fn required(key: String, value: Json) -> Property {
  Some(#(key, value))
}

/// A property that is present only when `value` holds one.
pub fn optional(
  key: String,
  value: Option(a),
  encode: fn(a) -> Json,
) -> Property {
  option.map(value, fn(present) { #(key, encode(present)) })
}

/// A merge-patch property: absent for `Keep`, null for `Clear`.
pub fn patch(key: String, value: Patch(a), encode: fn(a) -> Json) -> Property {
  case value {
    Keep -> None
    Clear -> Some(#(key, json.null()))
    Set(present) -> Some(#(key, encode(present)))
  }
}

/// A JSON object from a dictionary with string keys.
pub fn encode_dict(value: Dict(String, a), encode: fn(a) -> Json) -> Json {
  json.dict(value, fn(key) { key }, encode)
}

/// Any JSON value, as a strict decoder such as `albedo_json.decode` read it.
pub fn encode_dynamic(value: Dynamic) -> Json {
  albedo_json.to_json(value)
}

/// Decodes a merge-patch field that is present: null is `Clear`.
pub fn patch_decoder(decoder: Decoder(a)) -> Decoder(Patch(a)) {
  decode.optional(decoder)
  |> decode.map(fn(value) {
    case value {
      None -> Clear
      Some(present) -> Set(present)
    }
  })
}

/// Runs `decoder` on an object that has no property outside `keys`.
pub fn closed(keys: List(String), decoder: Decoder(a)) -> Decoder(a) {
  use properties <- decode.then(decode.dict(decode.string, decode.dynamic))
  case list.find(dict.keys(properties), fn(key) { !list.contains(keys, key) }) {
    Error(Nil) -> decoder
    Ok(key) -> refuse(decoder, "no property named " <> key)
  }
}

/// Fails with `expected`. `like` supplies the value a failed decoder
/// returns alongside its errors, since a generic decoder has no zero value.
fn refuse(like: Decoder(a), expected: String) -> Decoder(a) {
  use value <- decode.then(like)
  decode.failure(value, expected)
}

fn within(value: a, accepted: Bool, expected: String) -> Decoder(a) {
  case accepted {
    True -> decode.success(value)
    False -> decode.failure(value, expected)
  }
}

fn at_most(count: Int, limit: Option(Int)) -> Bool {
  case limit {
    None -> True
    Some(limit) -> count <= limit
  }
}

fn at_least(count: Int, limit: Option(Int)) -> Bool {
  case limit {
    None -> True
    Some(limit) -> count >= limit
  }
}

/// A string of `min_length` to `max_length` Unicode scalars and `min_bytes`
/// to `max_bytes` UTF-8 bytes, as `maxLength` and `x-max-utf8-bytes` count.
pub fn text(
  min_length min_length: Int,
  max_length max_length: Option(Int),
  min_bytes min_bytes: Int,
  max_bytes max_bytes: Option(Int),
) -> Decoder(String) {
  use value <- decode.then(decode.string)
  let bytes = bit_array.byte_size(bit_array.from_string(value))
  let accepted =
    bytes >= min_bytes
    && at_most(bytes, max_bytes)
    && scalars_at_least(value, bytes, min_length)
    && scalars_at_most(value, bytes, max_length)
  within(
    value,
    accepted,
    "String" <> range_text(min_length, max_length, "characters"),
  )
}

/// A string of at most `max_length` Unicode scalars.
pub fn text_max(max_length: Int) -> Decoder(String) {
  text(
    min_length: 0,
    max_length: Some(max_length),
    min_bytes: 0,
    max_bytes: None,
  )
}

/// A string has at most as many scalars as bytes, so the byte count often
/// settles a bound without counting scalars.
fn scalars_at_least(value: String, bytes: Int, minimum: Int) -> Bool {
  bytes >= minimum && { minimum <= 1 || scalars.length(value) >= minimum }
}

fn scalars_at_most(value: String, bytes: Int, maximum: Option(Int)) -> Bool {
  case maximum {
    None -> True
    Some(maximum) -> bytes <= maximum || scalars.length(value) <= maximum
  }
}

/// The expected count of a bounded decoder, such as " of 0 to 3 items".
fn range_text(minimum: Int, maximum: Option(Int), unit: String) -> String {
  " of "
  <> int.to_string(minimum)
  <> " to "
  <> case maximum {
    None -> "any number of"
    Some(maximum) -> int.to_string(maximum)
  }
  <> " "
  <> unit
}

/// An integer from `minimum` to `maximum`.
pub fn integer(
  minimum minimum: Option(Int),
  maximum maximum: Option(Int),
) -> Decoder(Int) {
  use value <- decode.then(decode.int)
  within(
    value,
    at_least(value, minimum) && at_most(value, maximum),
    "Int"
      <> number_bounds(
      option.map(minimum, int.to_string),
      option.map(maximum, int.to_string),
    ),
  )
}

/// A number from `minimum` to `maximum`. JSON writes a whole number without
/// a fraction, so an integer is accepted as a float.
pub fn number(
  minimum minimum: Option(Float),
  maximum maximum: Option(Float),
) -> Decoder(Float) {
  use value <- decode.then(
    decode.one_of(decode.float, [decode.map(decode.int, int.to_float)]),
  )
  let accepted = case minimum, maximum {
    Some(low), _ if value <. low -> False
    _, Some(high) if value >. high -> False
    _, _ -> True
  }
  within(
    value,
    accepted,
    "Float"
      <> number_bounds(
      option.map(minimum, float.to_string),
      option.map(maximum, float.to_string),
    ),
  )
}

fn number_bounds(minimum: Option(String), maximum: Option(String)) -> String {
  case minimum, maximum {
    None, None -> ""
    Some(low), None -> " of at least " <> low
    None, Some(high) -> " of at most " <> high
    Some(low), Some(high) -> " from " <> low <> " to " <> high
  }
}

/// A list of `min_items` to `max_items` items.
pub fn list_of(
  decoder: Decoder(a),
  min_items min_items: Int,
  max_items max_items: Option(Int),
) -> Decoder(List(a)) {
  use items <- decode.then(decode.list(decoder))
  let count = list.length(items)
  within(
    items,
    count >= min_items && at_most(count, max_items),
    "List" <> range_text(min_items, max_items, "items"),
  )
}

/// A list of at most `max_items` items.
pub fn list_max(decoder: Decoder(a), max_items: Int) -> Decoder(List(a)) {
  list_of(decoder, min_items: 0, max_items: Some(max_items))
}

/// An object of at most `max_properties` properties, keyed by name.
pub fn dict_of(
  decoder: Decoder(a),
  max_properties max_properties: Option(Int),
) -> Decoder(Dict(String, a)) {
  use properties <- decode.then(decode.dict(decode.string, decoder))
  within(
    properties,
    at_most(dict.size(properties), max_properties),
    "Dict" <> range_text(0, max_properties, "items"),
  )
}

/// An array of exactly two items.
pub fn pair(first: Decoder(a), second: Decoder(b)) -> Decoder(#(a, b)) {
  use head <- decode.field(0, first)
  use next <- decode.field(1, second)
  use items <- decode.then(decode.list(decode.dynamic))
  within(#(head, next), list.length(items) == 2, "List of 2 items")
}

/// An array of a first item and at most `max_rest` more.
pub fn head_and_rest(
  first: Decoder(a),
  rest: Decoder(b),
  max_rest max_rest: Option(Int),
) -> Decoder(#(a, List(b))) {
  use head <- decode.field(0, first)
  use items <- decode.then(decode.list(decode.dynamic))
  let tail = list.drop(items, 1)
  case
    list.try_map(tail, decode.run(_, rest)),
    at_most(list.length(tail), max_rest)
  {
    Ok(decoded), True -> decode.success(#(head, decoded))
    _, _ ->
      decode.failure(
        #(head, []),
        "List" <> range_text(1, option.map(max_rest, int.add(_, 1)), "items"),
      )
  }
}

/// A string equal to `value`, as a schema's `const` requires.
pub fn constant_string(value: String) -> Decoder(Nil) {
  use found <- decode.then(decode.string)
  within(Nil, found == value, "\"" <> value <> "\"")
}

/// An integer equal to `value`, as a schema's `const` requires.
pub fn constant_int(value: Int) -> Decoder(Nil) {
  use found <- decode.then(decode.int)
  within(Nil, found == value, int.to_string(value))
}

/// JSON null, the one value a `type: 'null'` schema allows.
pub fn null() -> Decoder(Nil) {
  use found <- decode.then(decode.optional(decode.dynamic))
  case found {
    None -> decode.success(Nil)
    Some(_) -> decode.failure(Nil, "Null")
  }
}

/// Encodes the value of a `type: 'null'` schema.
pub fn encode_null(_value: Nil) -> Json {
  json.null()
}

/// A union's discriminator: a string that is one of `values`.
pub fn tag(values: List(String)) -> Decoder(String) {
  use found <- decode.then(decode.string)
  within(
    found,
    list.contains(values, found),
    "one of " <> string.join(values, ", "),
  )
}
