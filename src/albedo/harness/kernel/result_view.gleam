//// How a stored python result reads in a request. Results are stored as JSON
//// for clients and reach the model as one JSON line of their status and the
//// fields that are set, then the output as printed, so code and logs arrive
//// unescaped (JSON-escaped Go source cost 28% more tokens).

import albedo/clock
import albedo/harness/sdk/transcript
import albedo/openai_api/types
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// How every stored cell result starts (`outcome_json`).
const stored_result = "{\"cell_id\":"

/// `input` as the request carries it: a python result in its text view.
pub fn request_input(input: types.Input) -> types.Input {
  request_entry(input, None)
}

/// `input` as the request carries it with its UTC timestamp (`at` in python
/// JSON headers, or a leading UTC line on other user and tool inputs).
pub fn request_entry(input: types.Input, at: Option(Int)) -> types.Input {
  case input {
    types.ToolOutput(id, stored, images) ->
      case string.starts_with(stored, stored_result) {
        True -> types.ToolOutput(id, model_text_at(stored, at), images)
        False -> transcript.stamp(input, at)
      }
    _ -> transcript.stamp(input, at)
  }
}

/// The text view of a stored result, or `stored` itself when it is not one
/// (a call that could not run has no status or output).
pub fn model_text(stored: String) -> String {
  model_text_at(stored, None)
}

fn model_text_at(stored: String, at: Option(Int)) -> String {
  case string.starts_with(stored, stored_result) {
    False -> stored
    True -> json.parse(stored, text_decoder(at)) |> result.unwrap(stored)
  }
}

fn text_decoder(at: Option(Int)) -> decode.Decoder(String) {
  use cell_id <- decode.field("cell_id", decode.string)
  use status <- decode.field("status", decode.string)
  use duration <- decode.field("duration", decode.optional(decode.float))
  use output <- decode.field("output", decode.string)
  use value <- decode.field("value", decode.string)
  use truncated <- decode.field("truncated", decode.bool)
  use repair <- decode.optional_field(
    "repair",
    None,
    decode.optional(decode.string),
  )
  use image_errors <- decode.optional_field(
    "image_errors",
    [],
    decode.list(decode.string),
  )
  let header =
    [
      Some(#("status", json.string(status))),
      option.map(duration, fn(seconds) { #("duration", json.float(seconds)) }),
      option.map(at, fn(milliseconds) {
        #("at", json.string(clock.utc_iso(milliseconds)))
      }),
      // output.read pages a truncated result by its id, and cells.read a
      // failure without a repair note, which would otherwise name it.
      case status, repair, truncated {
        "ok", _, False | _, Some(_), _ -> None
        _, _, _ -> Some(#("cell_id", json.string(cell_id)))
      },
      case value {
        "" -> None
        _ -> Some(#("value", json.string(value)))
      },
      case truncated {
        True -> Some(#("truncated", json.bool(True)))
        False -> None
      },
      option.map(repair, fn(note) { #("repair", json.string(note)) }),
      case image_errors {
        [] -> None
        errors -> Some(#("image_errors", json.array(errors, json.string)))
      },
    ]
    |> option.values
    |> json.object
    |> json.to_string
  decode.success(case output {
    "" -> header
    _ -> header <> "\n" <> output
  })
}
