//// Mistral's Chat Completions as albedo's shared client speaks it, with the
//// endpoint-specific fields: thinking streams as typed content
//// chunks, and replayed assistant messages and tool results carry only the
//// fields and the tool call ids Mistral accepts.

import albedo/openai_api
import albedo/openai_api/request as shared
import albedo/openai_api/sse
import albedo/openai_api/stream
import albedo/openai_api/types.{
  type Control, type Error, type Event, type Input, type Request, type Turn,
  Assistant, ChatCompletions, InvalidRequest, Replay, ToolOutput, User,
  UserImage,
}
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

pub type Client {
  Client(connection: types.Client, session_id: String)
}

pub fn client(base_url: String, key: String, session: String) -> Client {
  Client(openai_api.client(ChatCompletions, base_url, key), session)
}

pub fn stream(
  client: Client,
  request: Request,
  on_event: fn(Event) -> Control,
) -> Result(Turn, Error) {
  use _ <- result.try(openai_api.validate_client(client.connection))
  use _ <- result.try(
    case
      string.trim(client.session_id) == ""
      || openai_api.unsafe_header(client.session_id)
    {
      True -> Error(types.InvalidRequest("invalid Mistral session identity"))
      False -> Ok(Nil)
    },
  )
  use request <- result.try(prepare(request))
  openai_api.stream_encoded(
    client.connection,
    request,
    fn(protocol, request) { encode(client.session_id, protocol, request) },
    reducer(),
    on_event,
  )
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
    None | Some("none") -> False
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
      let id = native_tool_id(id)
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
    ChatCompletions ->
      case
        types.replay_json(item) |> json.to_string |> native_replay(thinking)
      {
        "" -> Ok([])
        message ->
          json.parse(message, types.replay_decoder(ChatCompletions))
          |> result.map(fn(item) { [Replay(item)] })
          |> result.replace_error(InvalidRequest(
            "replayed assistant message is not portable to Mistral",
          ))
      }
  }
}

/// The shared Chat Completions reducer, fed each chunk once its content
/// chunks are read as text and reasoning.
fn reducer() -> stream.Reducer {
  stream.wrap(
    stream.new(ChatCompletions),
    fn(state, data) { stream.feed(state, sse.Event("", native_chunk(data))) },
    fn(_) { Error(types.UnexpectedEnd) },
  )
}

@external(erlang, "albedo_mistral", "chunk")
fn native_chunk(data: String) -> String

@external(erlang, "albedo_mistral", "replay")
fn native_replay(json: String, thinking: Bool) -> String

@external(erlang, "albedo_mistral", "tool_id")
fn native_tool_id(id: String) -> String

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
