//// OpenAI-compatible /models lists. Providers retain their eligibility filters.

import gleam/bool
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result
import gleam/string

/// Reads ids, applies provider eligibility and returns a stable unique list.
/// Missing ids are skipped; malformed JSON or a missing data list is refused.
pub fn ids(
  body: BitArray,
  keep: fn(String) -> Bool,
) -> Result(List(String), String) {
  use rows <- result.try(
    case
      json.parse_bits(body, decode.at(["data"], decode.list(decode.dynamic)))
    {
      Ok(rows) -> Ok(rows)
      Error(json.UnableToDecode(_)) ->
        Error("unexpected /models response shape")
      Error(_) -> Error("invalid JSON from /models")
    },
  )
  Ok(
    rows
    |> list.filter_map(fn(row) {
      decode.run(row, decode.at(["id"], decode.string))
    })
    |> list.filter(keep)
    |> list.sort(string.compare)
    |> list.unique,
  )
}

/// The input modalities each model reports under `architecture`, as
/// OpenRouter and llama.cpp-style servers list them. Models without the field
/// are left out, so an absent list never reads as text-only.
pub fn input_modalities(body: BitArray) -> List(#(String, List(String))) {
  modalities(body, "input_modalities")
}

/// What each model reports it produces under `architecture`; a chat model
/// lists `text`. Models without the field are left out.
pub fn output_modalities(body: BitArray) -> List(#(String, List(String))) {
  modalities(body, "output_modalities")
}

/// The reasoning effort names each model reports at the row's top level, as
/// proxy gateways list them (`"efforts": ["low", "medium", ...]`). Models
/// without the field are left out, and entries that are not strings are
/// skipped.
pub fn efforts(body: BitArray) -> List(#(String, List(String))) {
  let row = {
    use id <- decode.field("id", decode.string)
    use efforts <- decode.field("efforts", decode.list(decode.dynamic))
    decode.success(#(
      id,
      list.filter_map(efforts, fn(value) {
        decode.run(value, decode.string) |> result.replace_error(Nil)
      }),
    ))
  }
  json.parse_bits(body, decode.at(["data"], decode.list(decode.dynamic)))
  |> result.unwrap([])
  |> list.filter_map(fn(item) { decode.run(item, row) })
}

fn modalities(body: BitArray, field: String) -> List(#(String, List(String))) {
  let row = {
    use id <- decode.field("id", decode.string)
    use modalities <- decode.subfield(
      ["architecture", field],
      decode.list(decode.string),
    )
    decode.success(#(id, modalities))
  }
  json.parse_bits(body, decode.at(["data"], decode.list(decode.dynamic)))
  |> result.unwrap([])
  |> list.filter_map(fn(item) { decode.run(item, row) })
}

pub fn root(endpoint: String) -> String {
  use <- bool.guard(when: !string.ends_with(endpoint, "/"), return: endpoint)
  root(string.remove_suffix(endpoint, "/"))
}
