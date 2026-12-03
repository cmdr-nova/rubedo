//// GitHub Copilot's wire: Chat Completions for most models, OpenAI Responses
//// for GPT-5 and later, Grok and MAI Code, and Anthropic Messages for Claude.
////
//// Copilot's own /models list names the endpoints each model is served on
//// (`supported_endpoints`); the catalog keeps that and `client` carries it, so
//// a model routes by what the list says. Until a list has been fetched, the
//// published model families stand in for it. Every route converts from and reduces back to portable ChatCompletions replay
//// items (`albedo_openai/bridge`), so switching models keeps the conversation.

import albedo_anthropic/request as messages_request
import albedo_anthropic/stream as messages_stream
import albedo_model.{type Error, type Request, Responses} as types
import albedo_model/cost
import albedo_model/refusal as openai_refusal
import albedo_openai
import albedo_openai/bridge
import albedo_openai/catalog as openai_catalog
import albedo_openai/request as openai_request
import albedo_openai/stream as reducer
import albedo_sdk/network_context
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree

pub type Client {
  Client(
    connection: albedo_openai.Client,
    session_id: String,
    /// The endpoints each model is served on, by lowercased id, as the
    /// account's /models list gave them; empty before one was fetched.
    served: Dict(String, List(String)),
  )
}

pub fn client(
  base_url: String,
  token: String,
  session: String,
  served: Dict(String, List(String)),
) -> Client {
  let connection = albedo_openai.client(types.ChatCompletions, base_url, token)
  Client(
    albedo_openai.Client(..connection, timeout_ms: 120_000),
    session,
    served,
  )
}

pub const api_version = "2026-08-01"

/// Identity accepted by Copilot, shared with its token/model API requests.
pub const identity =
  Identity(
    integration_id: "vscode-chat",
    editor_version: "vscode/1.104.1",
    editor_plugin_version: "copilot-chat/0.30.0",
    user_agent: "GitHubCopilotChat/0.30.0",
  )

pub type Identity {
  Identity(
    integration_id: String,
    editor_version: String,
    editor_plugin_version: String,
    user_agent: String,
  )
}

pub fn headers(client: Client, request: Request) -> List(#(String, String)) {
  let vision = case
    list.any(request.input, fn(input) {
      case input {
        types.UserImage(_, images) | types.ToolOutput(images: images, ..) ->
          images != []
        _ -> False
      }
    })
  {
    True -> [#("copilot-vision-request", "true")]
    False -> []
  }
  let initiator = case list.last(request.input) {
    Ok(types.User(_)) | Ok(types.UserImage(_, _)) -> "user"
    _ -> "agent"
  }
  let identity_headers =
    albedo_openai.headers(client.connection, [
      #("user-agent", identity.user_agent),
      #("editor-version", identity.editor_version),
      #("editor-plugin-version", identity.editor_plugin_version),
      #("copilot-integration-id", identity.integration_id),
      #("x-github-api-version", api_version),
    ])
  [
    #("x-initiator", initiator),
    #("x-interaction-id", client.session_id),
    #("x-interaction-type", "conversation-agent"),
    #("openai-intent", "conversation-edits"),
    ..list.append(vision, identity_headers)
  ]
}

fn validate(client: Client, model: String) -> Result(Nil, Error) {
  use _ <- result.try(albedo_openai.validate_client(client.connection))
  case
    string.trim(client.session_id) == ""
    || albedo_openai.unsafe_header(client.session_id)
    || albedo_openai.unsafe_header(model)
  {
    True ->
      Error(types.InvalidRequest("invalid GitHub Copilot session identity"))
    False -> Ok(Nil)
  }
}

pub type Route {
  ChatRoute
  ResponsesRoute
  MessagesRoute
}

/// The key `served` holds a model under.
pub fn served_key(model: String) -> String {
  string.lowercase(string.trim(model))
}

/// Which Copilot endpoint serves `model`: the one its listed
/// `supported_endpoints` name. A model listed on several keeps the route its
/// family usually takes when it is among them, and otherwise takes the first
/// listed that albedo speaks, Messages before Responses before Chat. A model
/// the list does not name, or names only on endpoints albedo does not speak,
/// takes the family's route.
pub fn route(served: Dict(String, List(String)), model: String) -> Route {
  let family = family_route(served_key(model))
  let listed =
    dict.get(served, served_key(model))
    |> result.unwrap([])
    |> list.filter_map(endpoint_route)
  case list.contains(listed, family) {
    True -> family
    False ->
      [MessagesRoute, ResponsesRoute, ChatRoute]
      |> list.find(list.contains(listed, _))
      |> result.unwrap(family)
  }
}

fn endpoint_route(endpoint: String) -> Result(Route, Nil) {
  case endpoint {
    "/chat/completions" -> Ok(ChatRoute)
    "/responses" -> Ok(ResponsesRoute)
    "/v1/messages" -> Ok(MessagesRoute)
    _ -> Error(Nil)
  }
}

/// The route a model family is published on, for a model no fetched list
/// names.
fn family_route(id: String) -> Route {
  case string.starts_with(id, "claude-"), responses_model(id) {
    True, _ -> MessagesRoute
    _, True -> ResponsesRoute
    False, False -> ChatRoute
  }
}

/// GPT-5 and later (except the chat-only `gpt-5-mini` alias), Grok and MAI Code
/// are served on `/responses`; Gemini and everything else on
/// `/chat/completions`.
fn responses_model(id: String) -> Bool {
  string.starts_with(id, "grok-")
  || string.starts_with(id, "mai-code-")
  || gpt_five_or_later(id)
}

fn gpt_five_or_later(id: String) -> Bool {
  case string.split_once(id, "-") {
    Ok(#("gpt", rest)) -> {
      let version =
        rest
        |> string.to_graphemes
        |> list.take_while(is_digit)
        |> string.concat
      case int.parse(version) {
        Ok(major) ->
          major >= 5
          && !string.starts_with(rest, "5-mini")
          && !string.starts_with(rest, "5-nano")
        Error(_) -> False
      }
    }
    _ -> False
  }
}

fn is_digit(character: String) -> Bool {
  list.contains(["0", "1", "2", "3", "4", "5", "6", "7", "8", "9"], character)
}

pub fn stream(
  client: Client,
  request: Request,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  use _ <- result.try(validate(client, request.model))
  case route(client.served, request.model) {
    ChatRoute -> {
      use prepared <- result.try(albedo_openai.encode_request(
        client.connection,
        request,
        encode_openai,
      ))
      albedo_openai.exchange(
        albedo_openai.Exchange(
          ..prepared,
          headers: headers(client, request),
          refusal:,
        ),
        network_context.transport(),
        reducer.reducer_with(client.connection.protocol, cost),
        on_event,
      )
    }
    ResponsesRoute -> {
      use exchange <- result.try(encode_responses(client, request))
      albedo_openai.exchange(
        exchange,
        network_context.transport(),
        bridge.responses_reducer(cost),
        on_event,
      )
    }
    MessagesRoute -> {
      use exchange <- result.try(encode_messages(client, request))
      albedo_openai.exchange(
        exchange,
        network_context.transport(),
        messages_stream.reducer(request.model, request.tools, cost),
        on_event,
      )
    }
  }
}

/// The cost that Copilot reports for a call, on any route:
/// `copilot_usage.total_nano_aiu` is a number of billionths of an AI credit,
/// and one credit costs one cent. A credit is part of the subscription, so the
/// amount is counted against the plan and is not charged to a balance.
pub fn cost(frame: Dynamic) -> Option(types.Cost) {
  cost.price_at(frame, ["copilot_usage", "total_nano_aiu"])
  |> option.map(fn(nanos) {
    types.Cost(
      charged_usd: None,
      counted_usd: Some(nanos /. nanos_per_dollar),
      listed_usd: None,
    )
  })
}

/// The nano AI units in one dollar: one billion in each AI credit, and one
/// credit costs one cent.
const nanos_per_dollar = 100_000_000_000.0

/// Copilot's failures on any of its routes. A 403 refuses a model the account
/// is not entitled to, a 404 a model it does not serve, and a 429 is lasting
/// when its words say quota or rate limit, since Copilot names no code for it.
pub fn refusal(status: Int, body: String) -> Error {
  case openai_refusal.openai(status, body), status {
    types.Refused(_, at, detail), 403 ->
      types.Refused(types.AccountBlocked(types.NotEntitled), at, detail)
    types.Refused(_, at, detail), 404 ->
      types.Refused(types.ModelUnavailable, at, detail)
    types.Refused(_, at, detail), 429 -> {
      let lower = string.lowercase(body)
      let lasting =
        string.contains(lower, "quota")
        || string.contains(lower, "rate limit")
        || openai_refusal.spent_quota(body)
      types.Refused(
        openai_refusal.limited(case lasting {
          True -> types.Lasting
          False -> types.Brief
        }),
        at,
        detail,
      )
    }
    refused, _ -> refused
  }
}

/// A ChatCompletions-projected request as a Copilot `/responses` exchange.
pub fn encode_responses(
  client: Client,
  request: Request,
) -> Result(albedo_openai.Exchange, Error) {
  use inputs <- result.try(bridge.responses_inputs(request.input))
  let rewritten = types.Request(..request, input: inputs)
  use body <- result.map(encode_openai(Responses, rewritten))
  albedo_openai.Exchange(
    base(client) <> "/responses",
    headers(client, request),
    body,
    client.connection.timeout_ms,
    None,
    client.connection.max_event_bytes,
    True,
    refusal:,
  )
}

/// The lease Copilot's Anthropic route honours on a cache write, measured
/// there on 2026-11-09: a marked request wrote hour-long entries, and the next
/// identical one read them back.
pub const cache_ttl_seconds = 3600

/// What `encode_messages` marks, as the request ledger records it.
pub fn cache_marks(request: Request) -> List(types.CacheMark) {
  messages_request.cache_marks(request, messages_cache_ttl(request.model))
}

/// A ChatCompletions-projected request as a Copilot `/v1/messages` exchange.
/// Copilot authorizes its Anthropic route with the bearer token, not
/// `x-api-key`, and takes Claude Code's interleaved-thinking beta. Marked
/// prefixes need the extended-TTL beta as well, which Copilot accepts.
pub fn encode_messages(
  client: Client,
  request: Request,
) -> Result(albedo_openai.Exchange, Error) {
  use body <- result.map(messages_request.encode_body_cached(
    request,
    messages_cache_ttl(request.model),
  ))
  let headers = [
    #("anthropic-version", "2023-06-01"),
    #(
      "anthropic-beta",
      case
        request.options.cache
        && messages_cache_ttl(request.model) == cache_ttl_seconds
      {
        True -> "interleaved-thinking-2025-05-14,extended-cache-ttl-2025-04-11"
        False -> "interleaved-thinking-2025-05-14"
      },
    ),
    ..headers(client, request)
  ]
  albedo_openai.Exchange(
    base(client) <> "/v1/messages",
    headers,
    body,
    client.connection.timeout_ms,
    None,
    client.connection.max_event_bytes,
    True,
    refusal:,
  )
}

fn messages_cache_ttl(model: String) -> Int {
  case family_route(served_key(model)) {
    MessagesRoute -> cache_ttl_seconds
    _ -> 300
  }
}

fn base(client: Client) -> String {
  openai_catalog.root(string.trim(client.connection.base_url))
}

/// Copilot's strict validation rejects schemas with optional tool parameters.
pub fn encode_openai(
  protocol: types.Protocol,
  request: Request,
) -> Result(string_tree.StringTree, Error) {
  let request =
    types.Request(
      ..request,
      tools: list.map(request.tools, fn(tool) {
        types.Tool(..tool, strict: False)
      }),
    )
  use fields <- result.map(openai_request.fields(protocol, request))
  json.to_string_tree(
    json.object(list.filter(fields, fn(field) { field.0 != "service_tier" })),
  )
}
