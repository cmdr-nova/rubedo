//// Mistral's Chat Completions as albedo's shared client speaks it, with the
//// endpoint-specific fields: thinking streams as typed content
//// chunks, and replayed assistant messages and tool results carry only the
//// fields and the tool call ids Mistral accepts.

import albedo_bytes/scalars
import albedo_model.{
  type Control, type Error, type Event, type Input, type Request, type Turn,
  Assistant, ChatCompletions, InvalidRequest, Replay, ToolOutput, User,
  UserImage,
} as types
import albedo_model/refusal as openai_refusal
import albedo_model_stream.{type Reducer}
import albedo_openai
import albedo_openai/request as shared
import albedo_openai/stream
import albedo_sdk/network_context
import albedo_sse as sse
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

pub type Client {
  Client(connection: albedo_openai.Client, session_id: String)
}

pub fn client(base_url: String, key: String, session: String) -> Client {
  Client(albedo_openai.client(ChatCompletions, base_url, key), session)
}

pub fn stream(
  client: Client,
  request: Request,
  on_event: fn(Event) -> Control,
) -> Result(Turn, Error) {
  use _ <- result.try(albedo_openai.validate_client(client.connection))
  use _ <- result.try(
    case
      string.trim(client.session_id) == ""
      || albedo_openai.unsafe_header(client.session_id)
    {
      True -> Error(types.InvalidRequest("invalid Mistral session identity"))
      False -> Ok(Nil)
    },
  )
  use request <- result.try(prepare(request))
  use prepared <- result.try(
    albedo_openai.encode_request(
      client.connection,
      request,
      fn(protocol, request) { encode(client.session_id, protocol, request) },
    ),
  )
  albedo_openai.exchange(
    albedo_openai.Exchange(..prepared, refusal: refusal),
    network_context.transport(),
    reducer(),
    on_event,
  )
}

/// Mistral's failures: 401 and 403 both mean the key, and a model it does not
/// serve answers 404, or a 400 that says so only in its message.
pub fn refusal(status: Int, body: String) -> types.Error {
  let detail = detail(body)
  let reason = case status {
    401 | 403 -> types.CredentialRejected
    404 -> types.ModelUnavailable
    400 ->
      case string.contains(string.lowercase(body), "invalid model") {
        True -> types.ModelUnavailable
        False -> types.Rejected
      }
    _ ->
      case openai_refusal.openai(status, body) {
        types.Refused(reason, ..) -> reason
        _ -> openai_refusal.by_status(status)
      }
  }
  types.Refused(reason, Some(status), detail)
}

/// Mistral's errors carry `message` at the top level: a string, or for a
/// refused field the validation detail, which is passed on as JSON.
fn detail(body: String) -> String {
  let message =
    decode.one_of(decode.at(["message"], decode.string), [
      decode.at(["message"], decode.dynamic)
        |> decode.map(fn(value) { json.to_string(types.encode_value(value)) }),
      decode.at(["error", "message"], decode.string),
    ])
  json.parse(body, message)
  |> result.unwrap(body)
  |> string.trim
}

/// Mistral takes no user message straight after tool results, so one of these
/// stands between them, as pi and oh-my-pi send.
const bridge = "I have processed the tool results."

/// The request with every replayed assistant message and tool result in
/// Mistral's shape. Reasoning is replayed only to a request that reasons:
/// Mistral Vibe sends none at effort `none`, and a model without efforts may
/// not take a thinking chunk at all.
fn prepare(request: Request) -> Result(Request, Error) {
  let thinking = case request.options.effort {
    None | Some(types.NoReasoning) -> False
    Some(_) -> True
  }
  use input <- result.map(prepare_inputs(request.input, thinking, [], []))
  types.Request(..request, input:)
}

/// Rewrites `inputs` in order. `images` holds the user messages carrying the
/// current run of tool results' images, which follow the run after a bridge.
fn prepare_inputs(
  inputs: List(Input),
  thinking: Bool,
  images: List(Input),
  done: List(Input),
) -> Result(List(Input), Error) {
  case inputs, done {
    [Assistant(""), ..rest], _ -> prepare_inputs(rest, thinking, images, done)
    [ToolOutput(id, text, attached), ..rest], _ -> {
      let id = tool_id(id)
      let #(text, images) = case attached {
        [] -> #(text, images)
        _ -> #(
          case text {
            "" -> "(see attached image)"
            _ -> text
          },
          [UserImage("Images from tool call " <> id <> ":", attached), ..images],
        )
      }
      prepare_inputs(rest, thinking, images, [ToolOutput(id, text, []), ..done])
    }
    _, [ToolOutput(..), ..] if images != [] ->
      prepare_inputs(
        inputs,
        thinking,
        [],
        list.append(images, [Assistant(bridge), ..done]),
      )
    [User(_) as next, ..rest], [ToolOutput(..), ..]
    | [UserImage(_, _) as next, ..rest], [ToolOutput(..), ..]
    -> prepare_inputs(rest, thinking, [], [next, Assistant(bridge), ..done])
    [Replay(item), ..rest], _ -> {
      use replayed <- result.try(replay(item, thinking))
      prepare_inputs(rest, thinking, [], list.append(replayed, done))
    }
    [other, ..rest], _ -> prepare_inputs(rest, thinking, [], [other, ..done])
    [], _ -> Ok(list.reverse(done))
  }
}

/// A replayed assistant message in Mistral's shape, or nothing when it has
/// neither content nor tool calls left. A Responses item passes through; the
/// shared encoder refuses it for any chat provider.
fn replay(
  item: types.ReplayItem,
  thinking: Bool,
) -> Result(List(Input), Error) {
  case types.replay_protocol(item) {
    types.Responses -> Ok([Replay(item)])
    ChatCompletions -> replay_chat_completions(item, thinking)
  }
}

fn replay_chat_completions(
  item: types.ReplayItem,
  thinking: Bool,
) -> Result(List(Input), Error) {
  use message <- result.try(
    types.inspect_item(item, replay_decoder())
    |> result.replace_error(InvalidRequest(
      "replayed assistant message is not portable to Mistral",
    )),
  )
  let content = replay_content(message, thinking)
  case content, message.calls {
    None, [] -> Ok([])
    _, calls -> {
      let fields = [
        #("role", json.string("assistant")),
        #("content", option.unwrap(content, json.null())),
      ]
      let fields = case calls {
        [] -> fields
        _ ->
          list.append(fields, [
            #("tool_calls", json.array(calls, encode_call)),
          ])
      }
      json.object(fields)
      |> types.replay_from_json(ChatCompletions, _)
      |> result.map(fn(item) { [Replay(item)] })
      |> result.replace_error(InvalidRequest(
        "replayed assistant message is not portable to Mistral",
      ))
    }
  }
}

/// The body Mistral is sent for `request` in `session`: the request in
/// Mistral's shape, encoded with only the fields Mistral documents.
pub fn body(session: String, request: Request) -> Result(StringTree, Error) {
  use request <- result.try(prepare(request))
  encode(session, ChatCompletions, request)
}

/// The shared Chat Completions reducer, fed each chunk once its content
/// chunks are read as text and reasoning.
pub fn reducer() -> Reducer {
  albedo_model_stream.wrap(
    stream.new(ChatCompletions),
    fn(state, data) { stream.feed(state, sse.Event("", chunk(data))) },
    fn(_) { Error(types.UnexpectedEnd) },
  )
}

fn json_value() -> decode.Decoder(json.Json) {
  decode.map(decode.dynamic, types.encode_value)
}

fn object(
  fields: dict.Dict(String, decode.Dynamic),
) -> dict.Dict(String, json.Json) {
  dict.map_values(fields, fn(_, value) { types.encode_value(value) })
}

fn chunk(data: String) -> String {
  case json.parse(data, chunk_decoder()) {
    Ok(#(value, True)) -> json.to_string(value)
    _ -> data
  }
}

fn chunk_decoder() -> decode.Decoder(#(json.Json, Bool)) {
  use fields <- decode.then(decode.dict(decode.string, decode.dynamic))
  use choices <- decode.field("choices", decode.list(choice_decoder()))
  decode.success(#(
    object(fields)
      |> dict.insert("choices", json.array(choices, fn(choice) { choice.0 }))
      |> dict.to_list
      |> json.object,
    list.any(choices, fn(choice) { choice.1 }),
  ))
}

fn choice_decoder() -> decode.Decoder(#(json.Json, Bool)) {
  decode.one_of(
    {
      use fields <- decode.then(decode.dict(decode.string, decode.dynamic))
      use delta <- decode.field("delta", delta_decoder())
      decode.success(#(
        object(fields)
          |> dict.insert("delta", delta.0)
          |> dict.to_list
          |> json.object,
        delta.1,
      ))
    },
    [decode.map(json_value(), fn(value) { #(value, False) })],
  )
}

fn delta_decoder() -> decode.Decoder(#(json.Json, Bool)) {
  use fields <- decode.then(decode.dict(decode.string, decode.dynamic))
  let kept =
    object(fields)
    |> dict.filter(fn(key, _) {
      list.contains(["role", "content", "tool_calls", "reasoning_content"], key)
    })
  let parts =
    dict.get(fields, "content")
    |> result.try(fn(value) {
      decode.run(value, decode.list(content_part_decoder()))
      |> result.replace_error(Nil)
    })
  let #(kept, changed) = case parts {
    Error(_) -> #(kept, dict.size(kept) != dict.size(fields))
    Ok(parts) -> {
      let text = parts |> list.map(fn(part) { part.0 }) |> string.concat
      let thinking = parts |> list.map(fn(part) { part.1 }) |> string.concat
      let kept = case text {
        "" -> dict.delete(kept, "content")
        _ -> dict.insert(kept, "content", json.string(text))
      }
      let kept = case thinking {
        "" -> kept
        _ -> dict.insert(kept, "reasoning_content", json.string(thinking))
      }
      #(kept, True)
    }
  }
  decode.success(#(kept |> dict.to_list |> json.object, changed))
}

fn content_part_decoder() -> decode.Decoder(#(String, String)) {
  decode.one_of(
    {
      use kind <- decode.field("type", decode.string)
      case kind {
        "text" -> {
          use text <- decode.field("text", decode.string)
          decode.success(#(text, ""))
        }
        "thinking" -> {
          use parts <- decode.field(
            "thinking",
            decode.list(thinking_text_decoder()),
          )
          decode.success(#("", string.concat(parts)))
        }
        _ -> decode.success(#("", ""))
      }
    },
    [decode.success(#("", ""))],
  )
}

fn thinking_text_decoder() -> decode.Decoder(String) {
  decode.one_of(decode.string, [
    decode.field("text", decode.string, decode.success),
    decode.success(""),
  ])
}

type ReplayCall {
  ReplayCall(id: String, name: String, arguments: json.Json)
}

type ReplayMessage {
  ReplayMessage(text: String, reasoning: String, calls: List(ReplayCall))
}

fn text_decoder() -> decode.Decoder(String) {
  decode.one_of(decode.string, [decode.success("")])
}

fn replay_decoder() -> decode.Decoder(ReplayMessage) {
  use text <- decode.optional_field("content", "", text_decoder())
  use reasoning_content <- decode.optional_field(
    "reasoning_content",
    "",
    text_decoder(),
  )
  use reasoning <- decode.optional_field("reasoning", "", text_decoder())
  use calls <- decode.optional_field(
    "tool_calls",
    [],
    decode.one_of(decode.list(replay_call_decoder()), [decode.success([])]),
  )
  let reasoning = case reasoning_content {
    "" -> reasoning
    value -> value
  }
  decode.success(ReplayMessage(
    text,
    reasoning,
    list.filter_map(calls, option.to_result(_, Nil)),
  ))
}

fn replay_call_decoder() -> decode.Decoder(option.Option(ReplayCall)) {
  decode.one_of(
    {
      use id <- decode.field("id", decode.string)
      use call <- decode.field("function", {
        use name <- decode.field("name", decode.string)
        use arguments <- decode.optional_field(
          "arguments",
          json.string("{}"),
          json_value(),
        )
        decode.success(ReplayCall(id, name, arguments))
      })
      decode.success(case id != "" && call.name != "" {
        True -> Some(call)
        False -> None
      })
    },
    [decode.success(None)],
  )
}

fn replay_content(
  message: ReplayMessage,
  thinking: Bool,
) -> option.Option(json.Json) {
  case thinking, message.reasoning, message.text {
    True, reasoning, text if reasoning != "" -> {
      let head =
        json.object([
          #("type", json.string("thinking")),
          #(
            "thinking",
            json.array(
              [
                json.object([
                  #("type", json.string("text")),
                  #("text", json.string(reasoning)),
                ]),
              ],
              fn(value) { value },
            ),
          ),
        ])
      let tail = case text {
        "" -> []
        _ -> [
          json.object([
            #("type", json.string("text")),
            #("text", json.string(text)),
          ]),
        ]
      }
      Some(json.array([head, ..tail], fn(value) { value }))
    }
    _, _, "" -> None
    _, _, text -> Some(json.string(text))
  }
}

fn encode_call(call: ReplayCall) -> json.Json {
  json.object([
    #("id", json.string(tool_id(call.id))),
    #("type", json.string("function")),
    #(
      "function",
      json.object([
        #("name", json.string(call.name)),
        #("arguments", call.arguments),
      ]),
    ),
  ])
}

fn tool_id(id: String) -> String {
  use <- bool.guard(
    when: string.code_unit_size(id) == 9
      && alphanumeric(bit_array.from_string(id)),
    return: id,
  )
  crypto.hash(crypto.Sha256, bit_array.from_string(id))
  |> bit_array.base16_encode
  |> string.lowercase
  |> scalars.take(9)
}

fn alphanumeric(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<byte, rest:bytes>>
      if byte >= 65
      && byte <= 90
      || byte >= 97
      && byte <= 122
      || byte >= 48
      && byte <= 57
    -> alphanumeric(rest)
    _ -> False
  }
}

/// Mistral requests usage implicitly and accepts `max_tokens`, not OpenAI's alias.
pub fn encode(
  session: String,
  protocol: types.Protocol,
  request: Request,
) -> Result(StringTree, Error) {
  use fields <- result.map(shared.fields(protocol, request))
  let fields = list.filter(fields, fn(field) { field.0 != "service_tier" })
  let fields = case protocol {
    types.Responses -> fields
    ChatCompletions -> {
      let fields =
        fields
        |> list.filter(fn(field) { field.0 != "stream_options" })
        |> list.map(fn(field) {
          case field {
            #("max_completion_tokens", value) -> #("max_tokens", value)
            _ -> field
          }
        })
      case request.options.cache {
        False -> fields
        True -> [#("prompt_cache_key", json.string(session)), ..fields]
      }
    }
  }
  json.to_string_tree(json.object(fields))
}
