//// GitHub Copilot's wire: Chat Completions for most models, OpenAI Responses
//// for GPT-5 and later, Grok and MAI Code, and Anthropic Messages for Claude.
////
//// Copilot serves each model family on the endpoint its own model list names;
//// the routing here follows the published families, since a settlement that
//// cannot stream is worse than a route the live list would have chosen. Every
//// route converts from and reduces back to portable ChatCompletions replay
//// items (`openai_api/bridge`), so switching models keeps the conversation.

import albedo/harness/extensions/bedrock/wire as bedrock_wire
import albedo/harness/extensions/claude/stream as claude_stream
import albedo/openai_api
import albedo/openai_api/bridge
import albedo/openai_api/cost
import albedo/openai_api/request as openai_request
import albedo/openai_api/stream as reducer
import albedo/openai_api/types.{type Client, type Error, type Request, Responses}
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree

pub type Route {
  ChatRoute
  ResponsesRoute
  MessagesRoute
}

/// Which Copilot endpoint serves `model`.
pub fn route(model: String) -> Route {
  let id = string.lowercase(string.trim(model))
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
  case route(request.model) {
    ChatRoute ->
      openai_api.stream_encoded(
        client,
        request,
        encode_openai,
        reducer.reducer_with(client.protocol, cost),
        on_event,
      )
    ResponsesRoute -> {
      use exchange <- result.try(encode_responses(client, request))
      openai_api.exchange(exchange, bridge.responses_reducer(cost), on_event)
    }
    MessagesRoute -> {
      use exchange <- result.try(encode_messages(client, request))
      openai_api.exchange(
        exchange,
        claude_stream.reducer_with(request.model, request.tools, cost),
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

/// A ChatCompletions-projected request as a Copilot `/responses` exchange.
pub fn encode_responses(
  client: Client,
  request: Request,
) -> Result(openai_api.Exchange, Error) {
  use inputs <- result.try(bridge.responses_inputs(request.input))
  let rewritten = types.Request(..request, input: inputs)
  use body <- result.map(encode_openai(Responses, rewritten))
  openai_api.Exchange(
    base(client) <> "/responses",
    openai_api.request_headers(client, request),
    body,
    client.timeout_ms,
    None,
    client.max_event_bytes,
    True,
  )
}

/// The lease Copilot's Anthropic route honours on a cache write, measured
/// there on 2026-11-09: a marked request wrote hour-long entries, and the next
/// identical one read them back.
pub const cache_ttl_seconds = 3600

/// What `encode_messages` marks, as the request ledger records it.
pub fn cache_marks(request: Request) -> List(types.CacheMark) {
  bedrock_wire.cache_marks(request, cache_ttl_seconds)
}

/// A ChatCompletions-projected request as a Copilot `/v1/messages` exchange.
/// Copilot authorizes its Anthropic route with the bearer token, not
/// `x-api-key`, and takes Claude Code's interleaved-thinking beta. Marked
/// prefixes need the extended-TTL beta as well, which Copilot accepts.
pub fn encode_messages(
  client: Client,
  request: Request,
) -> Result(openai_api.Exchange, Error) {
  use body <- result.map(bedrock_wire.encode_body_cached(
    request,
    cache_ttl_seconds,
  ))
  let headers = [
    #("anthropic-version", "2023-06-01"),
    #("anthropic-beta", case request.options.cache {
      True -> "interleaved-thinking-2025-05-14,extended-cache-ttl-2025-04-11"
      False -> "interleaved-thinking-2025-05-14"
    }),
    ..openai_api.request_headers(client, request)
  ]
  openai_api.Exchange(
    base(client) <> "/v1/messages",
    headers,
    body,
    client.timeout_ms,
    None,
    client.max_event_bytes,
    True,
  )
}

fn base(client: Client) -> String {
  string.remove_suffix(string.trim(client.base_url), "/")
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
