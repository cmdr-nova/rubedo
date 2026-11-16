//// OpenAI-compatible /models lists. Providers retain their eligibility filters.

import albedo/harness/sdk/http
import albedo_http/buffered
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

/// Shared /models transport; providers retain credentials and status policy.
pub fn fetch(
  endpoint: String,
  key: String,
  agent: String,
  timeout_ms: Int,
) -> Result(#(Int, BitArray), String) {
  let headers = case key {
    "" -> []
    key -> [#("authorization", "Bearer " <> key)]
  }
  http.get(
    root(endpoint) <> "/models",
    list.append(headers, [
      #("accept", "application/json"),
      #("user-agent", agent),
    ]),
    buffered.Timeouts(timeout_ms, 5000),
  )
}

pub fn root(endpoint: String) -> String {
  case string.ends_with(endpoint, "/") {
    True -> root(string.remove_suffix(endpoint, "/"))
    False -> endpoint
  }
}
