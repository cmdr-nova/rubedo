//// One call to an advertised operation: the request its kind sends, the
//// size limit on its result, and what a caller is told when it cannot run.
//// `bundle.call` owns the worker that runs it and its deadline.

import albedo_ext_mcp/catalogue
import albedo_ext_mcp/client
import albedo_ext_mcp/param_headers
import albedo_ext_mcp/progress
import albedo_model as types
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/string

const max_result_bytes = 4_194_304

/// The longest an operation may run while its server keeps reporting
/// progress, counted from when it was sent.
pub const ceiling_ms = 3_600_000

/// How long a call to `operation` may wait in all: its own timeout when that
/// is longer than the ceiling.
pub fn deadline(operation: catalogue.Operation) -> Int {
  int.max(operation.timeout, ceiling_ms)
}

/// Sends `operation` with `arguments` to its server's client: a tool call,
/// a resource read by `uri`, or a prompt by `name` with its `arguments`.
/// Each asks for progress, which goes to `report`, so its timeout is the
/// longest it may wait without hearing any, up to its `deadline`. `report`
/// runs in the client's process and must not block.
pub fn dispatch(
  operation: catalogue.Operation,
  connection: client.Client,
  arguments: Dynamic,
  report: fn(progress.Progress) -> Nil,
) -> Result(Dynamic, client.Failure) {
  case operation.kind {
    catalogue.Tool ->
      client.request_with_progress(
        connection,
        "tools/call",
        encode(
          object([
            #("name", dynamic.string(operation.raw)),
            #("arguments", arguments),
          ]),
        ),
        param_headers.values(operation.headers, arguments),
        operation.timeout,
        deadline(operation),
        report,
      )
    catalogue.Resource ->
      case decode.run(arguments, decode.at(["uri"], decode.string)) {
        Ok(uri) ->
          request(
            connection,
            "resources/read",
            [#("uri", dynamic.string(uri))],
            operation,
            report,
          )
        Error(_) -> Error(invalid_arguments)
      }
    catalogue.Prompt ->
      case decode.run(arguments, prompt_decoder()) {
        Ok(#(name, prompt_arguments)) ->
          request(
            connection,
            "prompts/get",
            [
              #("name", dynamic.string(name)),
              #("arguments", prompt_arguments),
            ],
            operation,
            report,
          )
        Error(_) -> Error(invalid_arguments)
      }
  }
}

const invalid_arguments = client.Invalid("invalid arguments")

fn prompt_decoder() -> decode.Decoder(#(String, Dynamic)) {
  use name <- decode.field("name", decode.string)
  use prompt_arguments <- decode.optional_field(
    "arguments",
    object([]),
    decode.dynamic,
  )
  case
    decode.run(prompt_arguments, decode.dict(decode.dynamic, decode.dynamic))
  {
    Ok(_) -> decode.success(#(name, prompt_arguments))
    Error(_) -> decode.failure(#(name, prompt_arguments), "prompt arguments")
  }
}

fn request(
  connection: client.Client,
  method: String,
  params: List(#(String, Dynamic)),
  operation: catalogue.Operation,
  report: fn(progress.Progress) -> Nil,
) -> Result(Dynamic, client.Failure) {
  client.request_with_progress(
    connection,
    method,
    encode(object(params)),
    [],
    operation.timeout,
    deadline(operation),
    report,
  )
}

/// A server's result as JSON, when it is within the safe output limit.
pub fn encode_result(value: Dynamic) -> Result(String, String) {
  let encoded = encode(value)
  case string.code_unit_size(encoded) <= max_result_bytes {
    True -> Ok(encoded)
    False -> Error("MCP result exceeded the safe output limit")
  }
}

pub fn unavailable(name: String) -> String {
  "MCP server '" <> name <> "' is unavailable"
}

/// A request the server refused before running it, for want of a sign-in.
pub fn needs_sign_in(name: String, reason: String) -> String {
  "MCP server '"
  <> name
  <> "' needs the user to sign in: "
  <> reason
  <> ". The request did not run; ask the user to sign in from the MCP settings."
}

fn object(fields: List(#(String, Dynamic))) -> Dynamic {
  fields
  |> dict.from_list
  |> dict.to_list
  |> list.map(fn(field) { #(dynamic.string(field.0), field.1) })
  |> dynamic.properties
}

fn encode(value: Dynamic) -> String {
  types.encode_value(value) |> json.to_string
}
