//// The emptiness and object checks also answer for Erlang terms a JSON parse
//// never produces, such as the other null aliases, tuples and atom keys.

import albedo_bytes/term
import albedo_json/fields
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/list

fn atom(name: String) -> Dynamic {
  atom.to_dynamic(atom.create(name))
}

pub fn semantically_empty_takes_null_aliases_and_empty_containers_test() -> Nil {
  let empty = [
    term.json_null(),
    dynamic.nil(),
    atom("undefined"),
    dynamic.string(""),
    dynamic.list([]),
    dynamic.array([]),
    dynamic.properties([]),
  ]
  assert list.all(empty, fields.semantically_empty)
  let present = [
    dynamic.bool(False),
    dynamic.bool(True),
    dynamic.int(0),
    dynamic.string("x"),
    dynamic.list([term.json_null()]),
    dynamic.array([term.json_null()]),
    dynamic.properties([#(dynamic.string("id"), term.json_null())]),
  ]
  assert !list.any(present, fields.semantically_empty)
}

pub fn object_fields_keeps_maps_with_only_string_keys_test() -> Nil {
  assert fields.object_fields(dynamic.properties([])) == Ok(dict.new())
  let nested = dynamic.list([dynamic.int(1), dynamic.properties([])])
  let object =
    dynamic.properties([
      #(dynamic.string("content"), dynamic.string("hello")),
      #(dynamic.string("opaque"), nested),
    ])
  assert fields.object_fields(object)
    == Ok(
      dict.from_list([
        #("content", dynamic.string("hello")),
        #("opaque", nested),
      ]),
    )
  let refused = [
    term.json_null(),
    dynamic.list([]),
    dynamic.int(42),
    dynamic.string("x"),
    dynamic.properties([#(atom("content"), dynamic.string("hello"))]),
    dynamic.properties([
      #(dynamic.string("content"), dynamic.string("hello")),
      #(dynamic.int(1), term.json_null()),
    ]),
  ]
  assert list.all(refused, fn(value) {
    fields.object_fields(value) == Error(dict.new())
  })
}
