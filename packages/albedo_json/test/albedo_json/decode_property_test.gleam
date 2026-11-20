//// Strict decoding (`albedo_json.decode`) of generated documents.
////
//// The contract in the module header: exactly one JSON value, surrounded by
//// whitespace at most, into native terms, refusing an object that names a
//// key twice. The defects are a value decoded wrongly (escapes, multibyte
//// text, nesting), a duplicate key at any depth let through, trailing
//// content accepted, and a crash on arbitrary bytes instead of an error.
//// Documents are written by `gleam/json`, an encoder independent of the
//// decoder under test.

import albedo_json
import albedo_property
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/json
import gleam/list
import gleam/string
import qcheck.{type Generator}

type Value {
  Null
  Boolean(Bool)
  Number(Int)
  Text(String)
  Array(List(Value))
  Object(List(#(String, Value)))
}

fn text() -> Generator(String) {
  qcheck.string_from(
    qcheck.from_generators(qcheck.codepoint_from_strings("a", ["b", " "]), [
      qcheck.codepoint_from_strings("\"", ["\\", "/", "\n", "\t", "\u{0001}"]),
      qcheck.codepoint_from_strings("é", ["€", "𝄞", "\u{2028}"]),
    ]),
  )
}

fn value(depth: Int) -> Generator(Value) {
  let leaves = [
    qcheck.map(qcheck.bool(), Boolean),
    qcheck.map(qcheck.bounded_int(-1_000_000_000, 1_000_000_000), Number),
    qcheck.map(text(), Text),
  ]
  case depth {
    0 -> qcheck.from_generators(qcheck.constant(Null), leaves)
    _ ->
      qcheck.from_generators(
        qcheck.constant(Null),
        list.append(leaves, [
          qcheck.map(
            qcheck.generic_list(value(depth - 1), qcheck.bounded_int(0, 3)),
            Array,
          ),
          qcheck.map(
            qcheck.generic_list(
              qcheck.tuple2(
                qcheck.from_generators(qcheck.constant("k"), [
                  qcheck.constant("key"),
                  qcheck.constant("é"),
                  text(),
                ]),
                value(depth - 1),
              ),
              qcheck.bounded_int(0, 3),
            ),
            // Distinct keys: the first of each name stays.
            fn(fields) { Object(dedupe(fields, [])) },
          ),
        ]),
      )
  }
}

fn dedupe(
  fields: List(#(String, Value)),
  seen: List(String),
) -> List(#(String, Value)) {
  case fields {
    [] -> []
    [#(key, value), ..rest] ->
      case list.contains(seen, key) {
        True -> dedupe(rest, seen)
        False -> [#(key, value), ..dedupe(rest, [key, ..seen])]
      }
  }
}

fn to_json(value: Value) -> json.Json {
  case value {
    Null -> json.null()
    Boolean(flag) -> json.bool(flag)
    Number(n) -> json.int(n)
    Text(text) -> json.string(text)
    Array(items) -> json.array(items, to_json)
    Object(fields) ->
      json.object(list.map(fields, fn(field) { #(field.0, to_json(field.1)) }))
  }
}

/// The native term the module header promises for `value`.
fn native(value: Value) -> Dynamic {
  case value {
    Null -> atom.to_dynamic(atom.create("null"))
    Boolean(flag) -> dynamic.bool(flag)
    Number(n) -> dynamic.int(n)
    Text(text) -> dynamic.string(text)
    Array(items) -> dynamic.list(list.map(items, native))
    Object(fields) ->
      fields
      |> list.map(fn(field) { #(field.0, native(field.1)) })
      |> dict.from_list
      |> coerce
  }
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> Dynamic

fn whitespace() -> Generator(String) {
  qcheck.map(
    qcheck.list_from(
      qcheck.from_generators(qcheck.constant(" "), [
        qcheck.constant("\n"),
        qcheck.constant("\t"),
        qcheck.constant("\r"),
      ]),
    ),
    string.concat,
  )
}

pub fn a_document_decodes_to_its_value_test() -> Nil {
  use #(value, before, after) <- albedo_property.run(
    300,
    qcheck.tuple3(value(3), whitespace(), whitespace()),
  )
  let document = before <> json.to_string(to_json(value)) <> after
  assert albedo_json.decode(bit_array.from_string(document))
    == Ok(native(value))
  // Encoding the decoded term reads back the same term.
  assert albedo_json.decode(
      bit_array.from_string(albedo_json.encode(native(value))),
    )
    == Ok(native(value))
}

/// Repeat one object's first key, at whatever depth that object sits.
fn duplicated(value: Value) -> Result(String, Nil) {
  case value {
    Object([#(key, first), ..rest]) -> {
      let fields =
        list.map(
          list.append([#(key, first), ..rest], [#(key, Null)]),
          fn(field) {
            "\"" <> escape(field.0) <> "\":" <> json.to_string(to_json(field.1))
          },
        )
      Ok("{" <> string.join(fields, ",") <> "}")
    }
    Object(fields) ->
      list.find_map(fields, fn(field) {
        case duplicated(field.1) {
          Ok(inner) ->
            Ok(
              "{"
              <> string.join(
                list.map(fields, fn(other) {
                  "\""
                  <> escape(other.0)
                  <> "\":"
                  <> case other.0 == field.0 {
                    True -> inner
                    False -> json.to_string(to_json(other.1))
                  }
                }),
                ",",
              )
              <> "}",
            )
          Error(Nil) -> Error(Nil)
        }
      })
    Array(items) ->
      list.index_fold(items, Error(Nil), fn(found, item, index) {
        case found, duplicated(item) {
          Ok(_), _ -> found
          Error(Nil), Ok(inner) ->
            Ok(
              "["
              <> string.join(
                list.index_map(items, fn(other, at) {
                  case at == index {
                    True -> inner
                    False -> json.to_string(to_json(other))
                  }
                }),
                ",",
              )
              <> "]",
            )
          Error(Nil), Error(Nil) -> Error(Nil)
        }
      })
    _ -> Error(Nil)
  }
}

fn escape(key: String) -> String {
  let quoted = json.to_string(json.string(key))
  string.slice(quoted, 1, string.length(quoted) - 2)
}

pub fn a_key_named_twice_at_any_depth_is_refused_test() -> Nil {
  use value <- albedo_property.run(300, value(3))
  case duplicated(value) {
    Ok(document) -> {
      assert albedo_json.decode(bit_array.from_string(document))
        == Error(albedo_json.DuplicateKey)
    }
    Error(Nil) -> Nil
  }
}

pub fn content_after_the_value_is_refused_test() -> Nil {
  use #(value, tail) <- albedo_property.run(
    200,
    qcheck.tuple2(
      value(2),
      qcheck.from_generators(qcheck.constant("x"), [
        qcheck.constant(" 1"),
        qcheck.constant("{}"),
        qcheck.constant(" null"),
        qcheck.constant(",1"),
      ]),
    ),
  )
  let document = json.to_string(to_json(value)) <> tail
  let assert Error(_) = albedo_json.decode(bit_array.from_string(document))
  Nil
}

pub fn arbitrary_bytes_end_in_a_value_or_an_error_test() -> Nil {
  let noise =
    qcheck.from_generators(qcheck.byte_aligned_bit_array(), [
      qcheck.map(
        qcheck.list_from(
          qcheck.from_generators(qcheck.constant("{"), [
            qcheck.constant("}"),
            qcheck.constant("[\"a\","),
            qcheck.constant("\"k\":"),
            qcheck.constant("\\u00"),
            qcheck.constant("1e999"),
            qcheck.constant("-0"),
            qcheck.string(),
          ]),
        ),
        fn(parts) { bit_array.from_string(string.concat(parts)) },
      ),
    ])
  use bytes <- albedo_property.run(500, noise)
  let _ = albedo_json.decode(bytes)
  Nil
}
