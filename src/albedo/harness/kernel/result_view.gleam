//// How a stored python result reads in a request. Results are stored as JSON
//// for clients and reach the model as one JSON line of their status and the
//// fields that are set, then the output as printed, so code and logs arrive
//// unescaped (JSON-escaped Go source cost 28% more tokens).

import albedo/harness/kernel/tool
import albedo/harness/sdk/message_content
import albedo/harness/sdk/transcript
import albedo/openai_api/types
import albedo_clock
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}

/// `input` as the request carries it with its UTC timestamp (`at` in python
/// JSON headers, or a leading UTC line on other user and tool inputs).
pub fn request_entry(
  input: types.Input,
  at: Option(Int),
  cell_calls: Set(String),
) -> types.Input {
  case input {
    types.ToolOutput(id, stored, images) ->
      case set.contains(cell_calls, id), stored_text(stored, at) {
        True, Ok(text) -> types.ToolOutput(id, text, images)
        _, _ -> transcript.stamp(input, at)
      }
    _ -> transcript.stamp(input, at)
  }
}

/// The ids of the calls to the cell tool in `inputs`.
pub fn cell_calls(inputs: List(types.Input)) -> Set(String) {
  list.flat_map(inputs, message_content.calls)
  |> list.filter(fn(call) { call.name == tool.name })
  |> list.map(fn(call) { call.id })
  |> set.from_list
}

/// The text view of a stored cell result. A call whose cell the tool could not
/// run, or whose outcome it lost, reports the cell id and why, and reaches the
/// model as saved. A call that could not run at all has an error reply, which
/// has no view.
fn stored_text(stored: String, at: Option(Int)) -> Result(String, Nil) {
  case json.parse(stored, text_decoder(at)) {
    Ok(text) -> Ok(text)
    Error(_) ->
      json.parse(stored, failure_decoder())
      |> result.replace(stored)
      |> result.replace_error(Nil)
  }
}

fn failure_decoder() -> decode.Decoder(Nil) {
  use _ <- decode.field("cell_id", decode.string)
  use _ <- decode.field("error", decode.string)
  decode.success(Nil)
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
        #("at", json.string(albedo_clock.utc_iso(milliseconds)))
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
