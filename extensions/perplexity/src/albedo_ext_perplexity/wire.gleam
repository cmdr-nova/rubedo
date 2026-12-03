//// The Perplexity Agent API, spoken through the OpenAI Responses schema as
//// Perplexity documents it. Two things differ from OpenAI's body: every input
//// item carries its `type`, and the body has no `include`,
//// `parallel_tool_calls`, or `text` field. Its stream is the Responses SSE
//// the shared reducer already reads, so only the route and the request belong
//// here.
////
//// The Agent API requires `max_output_tokens` for its `anthropic/*` models;
//// `extension.output_cap` fills that family's cap in when the session set none,
//// so this module only encodes what it is given.

import albedo_ext_perplexity/fast
import albedo_model.{
  type Input, type Request, type Tool, AnyTool, Assistant, AutoTool,
  InvalidRequest, NamedTool, NoTool, Replay, Responses, ToolOutput, Unsupported,
  User, UserImage,
} as types
import albedo_model/refusal as openai_refusal
import albedo_openai.{type Client}
import albedo_openai/catalog as openai_catalog
import albedo_openai/replay
import albedo_openai/request as request_encoding
import albedo_openai/stream as reducer
import albedo_sdk/network_context
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

/// Streams `request` through the Agent API and reduces its events, settling
/// the turn only once the response is complete.
pub fn stream(
  client: Client,
  request: Request,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  stream_for_mode(client, request, False, on_event)
}

/// Streams a request with an explicit Fast-mode choice, validating eligibility
/// before sending any request to the Agent API.
pub fn stream_for_mode(
  client: Client,
  request: Request,
  fast_enabled: Bool,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  use exchange <- result.try(encode_for_mode(client, request, fast_enabled))
  albedo_openai.exchange(
    exchange,
    network_context.transport(),
    reducer.reducer(Responses),
    on_event,
  )
}

/// The streaming POST for `request`: the canonical `/agent` route under the
/// profile's endpoint, with albedo's own bearer authorization.
pub fn encode(
  client: Client,
  request: Request,
) -> Result(albedo_openai.Exchange, types.Error) {
  encode_for_mode(client, request, False)
}

/// Explicit mode-aware Agent API exchange; normal `encode` remains unchanged.
pub fn encode_for_mode(
  client: Client,
  request: Request,
  fast_enabled: Bool,
) -> Result(albedo_openai.Exchange, types.Error) {
  use _ <- result.try(albedo_openai.validate_client(client))
  use body <- result.try(body(request, fast_enabled))
  Ok(albedo_openai.Exchange(
    openai_catalog.root(client.base_url) <> "/agent",
    albedo_openai.headers(client, []),
    body,
    client.timeout_ms,
    None,
    client.max_event_bytes,
    True,
    refusal: refusal,
  ))
}

/// Perplexity's failures: 401 and 403 both mean the key, 402 an empty balance,
/// and a model it drops answers 404 on the model route or a 400 naming it on
/// the Agent API, where only the prose says so.
pub fn refusal(status: Int, body: String) -> types.Error {
  let refused = openai_refusal.openai(status, body)
  case refused, status {
    types.Refused(_, at, detail), 401 | types.Refused(_, at, detail), 403 ->
      types.Refused(types.CredentialRejected, at, detail)
    types.Refused(_, at, detail), 402 ->
      types.Refused(types.AccountBlocked(types.OutOfCredit), at, detail)
    types.Refused(_, at, detail), 404 ->
      types.Refused(types.ModelUnavailable, at, detail)
    types.Refused(_, at, detail), 400 ->
      case names_an_unsupported_model(detail) {
        True -> types.Refused(types.ModelUnavailable, at, detail)
        False -> refused
      }
    _, _ -> refused
  }
}

fn names_an_unsupported_model(message: String) -> Bool {
  let message = string.lowercase(message)
  string.contains(message, "model") && string.contains(message, "not supported")
}

fn body(
  request: Request,
  fast_enabled: Bool,
) -> Result(StringTree, types.Error) {
  use _ <- result.try(case fast_enabled && !fast.supports(request.model) {
    True ->
      Error(InvalidRequest(
        "Perplexity priority tier is not documented for this Agent API model",
      ))
    False -> Ok(Nil)
  })
  use _ <- result.try(validate(request))
  use input <- result.try(encode_inputs(request.input, []))
  let fields = [
    #("model", json.string(request.model)),
    #("stream", json.bool(True)),
    #("store", json.bool(False)),
    #("input", json.preprocessed_array(input)),
  ]
  let fields = case fast_enabled {
    True -> [#("service_tier", json.string(fast.mode)), ..fields]
    False -> fields
  }
  let fields =
    optional(fields, "instructions", request.instructions, json.string)
  let fields =
    optional(fields, "max_output_tokens", request.max_output_tokens, json.int)
  let fields = case request.tools {
    [] -> fields
    tools -> [#("tools", json.array(tools, tool)), ..fields]
  }
  let options = request.options
  let fields = optional(fields, "tool_choice", options.tool_choice, tool_choice)
  let fields = case options.effort {
    None -> fields
    Some(effort) -> [
      #(
        "reasoning",
        json.object([#("effort", json.string(types.effort_name(effort)))]),
      ),
      ..fields
    ]
  }
  let fields = optional(fields, "temperature", options.temperature, json.float)
  let fields = optional(fields, "top_p", options.top_p, json.float)
  use fields <- result.try(case options.format {
    None -> Ok(fields)
    Some(format) ->
      response_format(format)
      |> result.map(fn(encoded) { [#("response_format", encoded), ..fields] })
  })
  Ok(json.to_string_tree(json.object(fields)))
}

fn validate(request: Request) -> Result(Nil, types.Error) {
  case string.trim(request.model), request.max_output_tokens {
    "", _ -> Error(InvalidRequest("model must not be empty"))
    _, Some(tokens) if tokens <= 0 ->
      Error(InvalidRequest("max_output_tokens must be positive"))
    _, _ -> validate_tools(request.tools)
  }
}

fn validate_tools(tools: List(Tool)) -> Result(Nil, types.Error) {
  tools
  |> list.try_each(fn(tool) {
    case string.trim(tool.name) {
      "" -> Error(InvalidRequest("tool name must not be empty"))
      _ -> Ok(Nil)
    }
  })
}

fn encode_inputs(
  inputs: List(Input),
  encoded: List(Json),
) -> Result(List(Json), types.Error) {
  case inputs {
    [] -> Ok(list.reverse(encoded))
    [input, ..rest] -> {
      use encoded_input <- result.try(encode_input(input))
      case encoded_input {
        Some(encoded_input) -> encode_inputs(rest, [encoded_input, ..encoded])
        None -> encode_inputs(rest, encoded)
      }
    }
  }
}

fn encode_input(input: Input) -> Result(Option(Json), types.Error) {
  case input {
    User(text) -> Ok(Some(message("user", json.string(text))))
    Assistant(text) -> Ok(Some(message("assistant", json.string(text))))
    UserImage(text, images) -> Ok(Some(message("user", parts(text, images))))
    ToolOutput(call_id, text, images) ->
      Ok(
        Some(
          json.object([
            #("type", json.string("function_call_output")),
            #("call_id", json.string(call_id)),
            #("output", case images {
              [] -> json.string(text)
              _ -> parts(text, images)
            }),
          ]),
        ),
      )
    Replay(item) ->
      case types.replay_protocol(item) {
        Responses -> Ok(replayed(item))
        _ -> Error(InvalidRequest("cannot replay output across protocols"))
      }
  }
}

/// A stored output item, unless it is one Perplexity only ever produces. Its
/// input items are a documented set — messages, function calls and their
/// results, MCP calls and approvals — while its output also carries
/// `search_results` and the other built-in tools' results. Replaying one of
/// those would answer the next turn with a 400 nobody can act on, so it is
/// left out; nothing albedo asks for produces one, and this guards against a
/// provider change rather than a loss the model caused.
fn replayed(item: types.ReplayItem) -> Option(Json) {
  let item = replay.repair(item)
  case types.inspect_item(item, decode.at(["type"], decode.string)) {
    Ok(kind) ->
      case list.contains(input_item_types, kind) {
        True -> Some(types.replay_json(item))
        False -> None
      }
    Error(_) -> Some(types.replay_json(item))
  }
}

const input_item_types = [
  "message", "function_call", "function_call_output", "mcp_call",
  "mcp_list_tools", "mcp_approval_request", "mcp_approval_response",
]

/// One input message. Perplexity discriminates its input items by `type`, so
/// a message carries the field OpenAI leaves out.
fn message(role: String, content: Json) -> Json {
  json.object([
    #("type", json.string("message")),
    #("role", json.string(role)),
    #("content", content),
  ])
}

/// `text` and `images` as the content parts one input item carries.
fn parts(text: String, images: List(types.Image)) -> Json {
  let images =
    list.map(images, fn(image) {
      let #(mime_type, _, _, _) = types.image_meta(image)
      json.object([
        #("type", json.string("input_image")),
        #(
          "image_url",
          request_encoding.data_url(mime_type, types.image_data(image)),
        ),
      ])
    })
  let parts = case text {
    "" -> images
    _ -> [
      json.object([
        #("type", json.string("input_text")),
        #("text", json.string(text)),
      ]),
      ..images
    ]
  }
  json.preprocessed_array(parts)
}

fn tool(tool: Tool) -> Json {
  json.object([
    #("type", json.string("function")),
    #("name", json.string(tool.name)),
    #("description", json.string(tool.description)),
    #("parameters", tool.parameters),
    #("strict", json.bool(tool.strict)),
  ])
}

fn tool_choice(choice: types.ToolChoice) -> Json {
  case choice {
    AutoTool -> json.string("auto")
    NoTool -> json.string("none")
    AnyTool -> json.string("required")
    NamedTool(name) ->
      json.object([
        #("type", json.string("function")),
        #("name", json.string(name)),
      ])
  }
}

/// Perplexity takes `response_format` where OpenAI's Responses takes
/// `text.format`, and only ever a schema.
fn response_format(format: types.Format) -> Result(Json, types.Error) {
  case format {
    types.JsonSchema(name, schema, strict) ->
      Ok(
        json.object([
          #("type", json.string("json_schema")),
          #(
            "json_schema",
            json.object([
              #("name", json.string(name)),
              #("schema", schema),
              #("strict", json.bool(strict)),
            ]),
          ),
        ]),
      )
    types.JsonObject ->
      Error(Unsupported(
        "Perplexity's Agent API takes a JSON schema, not a bare JSON object",
      ))
  }
}

fn optional(
  fields: List(#(String, Json)),
  key: String,
  value: Option(a),
  encode: fn(a) -> Json,
) -> List(#(String, Json)) {
  case value {
    None -> fields
    Some(value) -> [#(key, encode(value)), ..fields]
  }
}
