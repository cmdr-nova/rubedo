//// The body the Responses count endpoint (`POST /responses/input_tokens`)
//// takes: the fields of a Responses request that shape its input, without
//// the ones that only steer generation or transport.

import albedo/openai_api/bridge
import albedo/openai_api/request as encode
import albedo/openai_api/types.{type Error, type Request, Responses}
import gleam/json.{type Json}
import gleam/option.{None, Some}
import gleam/result

/// `responses_body` of a request whose history is portable Chat Completions,
/// as a provider that streams Chat Completions but counts on Responses holds
/// it: assistant turns become the Responses items they correspond to.
pub fn portable_responses_body(request: Request) -> Result(Json, Error) {
  use input <- result.try(bridge.responses_inputs(request.input))
  responses_body(types.Request(..request, input:))
}

pub fn responses_body(request: Request) -> Result(Json, Error) {
  use _ <- result.try(encode.validate(request))
  use input <- result.map(encode.inputs(Responses, request.input))
  let options = request.options
  [
    Some(#("model", json.string(request.model))),
    Some(#("input", json.preprocessed_array(input))),
    option.map(request.instructions, fn(text) {
      #("instructions", json.string(text))
    }),
    case request.tools {
      [] -> None
      tools -> Some(#("tools", encode.encode_tools(Responses, tools)))
    },
    option.map(options.tool_choice, fn(choice) {
      #("tool_choice", encode.tool_choice(Responses, choice))
    }),
    option.map(options.effort, fn(effort) {
      #(
        "reasoning",
        json.object([#("effort", json.string(types.effort_name(effort)))]),
      )
    }),
    option.map(options.format, fn(format) {
      #(
        "text",
        json.object([#("format", encode.response_format(Responses, format))]),
      )
    }),
  ]
  |> option.values
  |> json.object
}
