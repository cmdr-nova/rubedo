//// Decoders for native settings projections. Distinguish a malformed
//// section from a bad value so the host can preserve its refusal contract.

import albedo_sdk/settings_store
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/result

pub type Error {
  InvalidSection
  InvalidValue
}

pub fn null() -> Dynamic {
  settings_store.null()
}

pub fn object(fields: List(#(String, Dynamic))) -> Dynamic {
  dynamic.properties(
    list.map(fields, fn(field) { #(dynamic.string(field.0), field.1) }),
  )
}

pub fn fields(value: Dynamic) -> Result(Dict(String, Dynamic), Error) {
  decode.run(value, decode.dict(decode.string, decode.dynamic))
  |> result.replace_error(InvalidSection)
}

pub fn section_fields(
  parent: Dict(String, Dynamic),
  name: String,
) -> Result(Dict(String, Dynamic), Error) {
  case dict.get(parent, name) {
    Ok(saved) -> fields(saved)
    Error(_) -> Ok(dict.new())
  }
}
