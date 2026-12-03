//// Shared OpenCode gateway request encoding and usage interpretation.
//// Provider routing, account identity and headers remain provider-owned.

import albedo_model.{type Error, type Request, Responses} as types
import albedo_model/cost
import albedo_model_stream.{type Reducer}
import albedo_openai
import albedo_openai/bridge
import albedo_openai/catalog as openai_catalog
import albedo_openai/refusal
import albedo_openai/request as openai_request
import gleam/dynamic.{type Dynamic}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

/// Canonical inference base URL; `/zen/go/v1` is rewritten to `/inference/go/v1`
/// so Gemini's `/models/{id}:streamGenerateContent` route resolves on the
/// direct inference gateway.
pub fn base_url(url: String) -> String {
  let trimmed = openai_catalog.root(string.trim(url))
  case trimmed {
    "https://opencode.ai/zen/go/v1" -> "https://opencode.ai/inference/go/v1"
    _ -> trimmed
  }
}

/// Encodes a ChatCompletions-projected request into an OpenAI `/responses`
/// exchange for OpenCode Go models backed by Responses (GPT, Grok, Muse Spark).
pub fn encode_responses(
  client: albedo_openai.Client,
  headers: List(#(String, String)),
  request: Request,
) -> Result(albedo_openai.Exchange, Error) {
  use inputs <- result.try(bridge.responses_inputs(request.input))
  let rewritten = types.Request(..request, input: inputs)
  use body <- result.map(encode_openai(Responses, rewritten))
  albedo_openai.Exchange(
    base_url(client.base_url) <> "/responses",
    headers,
    body,
    client.timeout_ms,
    None,
    client.max_event_bytes,
    True,
    refusal: refusal.http,
  )
}

/// Reduces an OpenAI `/responses` SSE stream into a Turn whose replay item is a
/// single portable `ChatCompletions` assistant message.
pub fn responses_reducer() -> Reducer {
  bridge.responses_reducer(cost)
}

/// The cost that OpenCode Go reports for a call. `cost` is money charged to a
/// balance or a key. `opencode.allowance` is the amount that a Go plan counted
/// against its limit. `opencode.list_cost` is the list price of the call when a
/// plan included it. A call that a plan covers reports zero charged and still
/// names the last two figures.
pub fn cost(frame: Dynamic) -> Option(types.Cost) {
  let figures =
    types.Cost(
      charged_usd: cost.in_usage(frame, ["cost"]),
      counted_usd: cost.in_usage(frame, ["opencode", "allowance"]),
      listed_usd: cost.in_usage(frame, ["opencode", "list_cost"]),
    )
  case cost.priced(figures) {
    True -> Some(figures)
    False -> None
  }
}

/// The gateway does not accept OpenAI service tiers on either OpenAI route.
pub fn encode_openai(
  protocol: types.Protocol,
  request: Request,
) -> Result(StringTree, Error) {
  use fields <- result.map(openai_request.fields(protocol, request))
  json.to_string_tree(
    json.object(list.filter(fields, fn(field) { field.0 != "service_tier" })),
  )
}
