//// Shared OpenCode gateway request encoding and usage interpretation.
//// Provider routing, account identity and headers remain provider-owned.

import albedo/openai_api
import albedo/openai_api/bridge
import albedo/openai_api/cost
import albedo/openai_api/refusal
import albedo/openai_api/request as openai_request
import albedo/openai_api/stream as reducer
import albedo/openai_api/types.{type Error, type Request, Responses}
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
  let trimmed = string.remove_suffix(string.trim(url), "/")
  case trimmed {
    "https://opencode.ai/zen/go/v1" -> "https://opencode.ai/inference/go/v1"
    _ -> trimmed
  }
}

/// Encodes a ChatCompletions-projected request into an OpenAI `/responses`
/// exchange for OpenCode Go models backed by Responses (GPT, Grok, Muse Spark).
pub fn encode_responses(
  client: openai_api.Client,
  headers: List(#(String, String)),
  request: Request,
) -> Result(openai_api.Exchange, Error) {
  use inputs <- result.try(bridge.responses_inputs(request.input))
  let rewritten = types.Request(..request, input: inputs)
  use body <- result.map(encode_openai(Responses, rewritten))
  openai_api.Exchange(
    base_url(client.base_url) <> "/responses",
    headers,
    body,
    client.timeout_ms,
    None,
    client.max_event_bytes,
    True,
    refusal: refusal.openai,
  )
}

/// Reduces an OpenAI `/responses` SSE stream into a Turn whose replay item is a
/// single portable `ChatCompletions` assistant message.
pub fn responses_reducer() -> reducer.Reducer {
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
