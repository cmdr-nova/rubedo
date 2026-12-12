//// Shared validation and value operations for native settings patches.

import albedo_sdk/settings_store
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/result
import gleam/string

pub type Refusal =
  #(Int, String, String)

pub type Object =
  Dict(String, Dynamic)

pub fn invalid() -> Refusal {
  #(400, "invalid_request", "invalid settings candidate")
}

pub fn unpublished() -> Refusal {
  #(
    503,
    "settings_unavailable",
    "Albedo could not complete the settings request.",
  )
}

pub fn ensure(condition: Bool, refusal: Refusal) -> Result(Nil, Refusal) {
  use <- bool.guard(when: condition, return: Ok(Nil))
  Error(refusal)
}

/// The object under `key`, empty when absent. A value there that is not an
/// object is a settings failure, whether saved or patched.
pub fn section(document: Object, key: String) -> Result(Object, Refusal) {
  settings_store.section(document, key) |> result.replace_error(unpublished())
}

/// An object holding only `allowed` fields.
pub fn fields(value: Object, allowed: List(String)) -> Result(Nil, Refusal) {
  ensure(list.all(dict.keys(value), list.contains(allowed, _)), invalid())
}

pub fn fields_of(
  value: Dynamic,
  allowed: List(String),
) -> Result(Object, Refusal) {
  use value <- result.try(object_or_invalid(value))
  use _ <- result.try(fields(value, allowed))
  Ok(value)
}

pub fn text(value: Dynamic, min: Int, max: Int) -> Result(String, Refusal) {
  case decode.run(value, decode.string) {
    Ok(text) -> {
      let size = string.code_unit_size(text)
      case size >= min && size <= max {
        True -> Ok(text)
        False -> Error(invalid())
      }
    }
    Error(_) -> Error(invalid())
  }
}

pub fn nullable_text(value: Dynamic, max: Int) -> Result(Nil, Refusal) {
  use <- bool.guard(when: value == null(), return: Ok(Nil))
  text(value, 1, max) |> result.replace(Nil)
}

pub fn counter(value: Dynamic, min: Int, max: Int) -> Result(Nil, Refusal) {
  case decode.run(value, decode.int) {
    Ok(number) if number >= min && number <= max -> Ok(Nil)
    _ -> Error(invalid())
  }
}

pub fn translate(fields: Object, names: List(#(String, String))) -> Object {
  list.filter_map(names, fn(name) {
    dict.get(fields, name.0) |> result.map(fn(value) { #(name.1, value) })
  })
  |> dict.from_list
}

/// A patch value that is JSON null or something else.
pub type Value {
  Null
  Present(Dynamic)
}

pub fn classify(value: Dynamic) -> Value {
  use <- bool.guard(when: is_null(value), return: Null)
  Present(value)
}

pub fn is_null(value: Dynamic) -> Bool {
  value == null()
}

pub fn text_of(value: Dynamic) -> Result(String, Nil) {
  decode.run(value, decode.string) |> result.replace_error(Nil)
}

pub fn get_or(fields: Object, name: String, default: Dynamic) -> Dynamic {
  dict.get(fields, name) |> result.unwrap(default)
}

pub fn object_or_invalid(value: Dynamic) -> Result(Object, Refusal) {
  decode.run(value, decode.dict(decode.string, decode.dynamic))
  |> result.replace_error(invalid())
}

pub fn empty() -> Dynamic {
  dynamic_of(dict.new())
}

pub fn null() -> Dynamic {
  settings_store.null()
}

pub fn dynamic_of(value: a) -> Dynamic {
  settings_store.to_dynamic(value)
}
