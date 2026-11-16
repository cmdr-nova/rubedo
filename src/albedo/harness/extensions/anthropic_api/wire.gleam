//// Portable Anthropic Messages for custom bearer-authenticated gateways.

import albedo/anthropic_api/refusal
import albedo/anthropic_api/request as messages
import albedo/anthropic_api/stream as messages_stream
import albedo/harness/extensions/anthropic_api/thinking
import albedo/harness/sdk/network_context
import albedo/harness/sdk/profiles as configuration
import albedo/harness/sdk/token_count
import albedo/openai_api
import albedo/openai_api/catalog
import albedo/openai_api/cost
import albedo/openai_api/types
import gleam/bool
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub const cache_ttl_seconds = 300

pub const blocks_detail = "anthropic-api.blocks"

/// Refuse unsafe URLs and header values before transport acquires a socket.
pub fn valid_endpoint(endpoint: String) -> Bool {
  endpoint != ""
  && configuration.valid_key_endpoint(endpoint)
  && !string.contains(endpoint, "\\")
  && !list_controls(endpoint)
}

fn list_controls(value: String) -> Bool {
  value
  |> string.to_utf_codepoints
  |> list.any(fn(point) {
    let value = string.utf_codepoint_to_int(point)
    value <= 32 || value == 127
  })
}

pub fn stream(
  client: openai_api.Client,
  request: types.Request,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  use exchange <- result.try(encode(client, request))
  openai_api.exchange(
    exchange,
    network_context.transport(),
    messages_stream.reducer_with_details(
      request.model,
      request.tools,
      cost.gateway,
      blocks_detail,
    ),
    on_event,
  )
}

pub fn encode(
  client: openai_api.Client,
  request: types.Request,
) -> Result(openai_api.Exchange, types.Error) {
  use _ <- result.try(openai_api.validate_client(client))
  use <- bool.guard(
    !valid_endpoint(client.base_url)
      || !configuration.valid_api_key(client.api_key),
    Error(types.InvalidRequest("Anthropic API key or baseUrl is invalid")),
  )
  use thinking_fields <- result.try(thinking.fields(request))
  use fields <- result.try(messages.fields(
    request,
    Some(cache_ttl_seconds),
    Some(blocks_detail),
  ))
  let body =
    thinking_fields
    |> list.append(fields)
    |> json.object
    |> json.to_string_tree
  Ok(openai_api.Exchange(
    catalog.root(client.base_url) <> "/messages",
    openai_api.headers(client, [#("anthropic-version", "2023-06-01")]),
    body,
    client.timeout_ms,
    None,
    client.max_event_bytes,
    True,
    refusal: refusal.http,
  ))
}

/// Messages counts a request at `/messages/count_tokens`.
pub fn count_endpoint(client: openai_api.Client) -> token_count.Endpoint {
  token_count.Endpoint(
    catalog.root(client.base_url) <> "/messages/count_tokens",
    openai_api.headers(client, [#("anthropic-version", "2023-06-01")]),
    ["input_tokens"],
    refusal.http,
    token_count.NotFound,
  )
}

/// The request as `/messages/count_tokens` takes it.
pub fn count_body(request: types.Request) -> Result(json.Json, types.Error) {
  messages.count_fields(request, Some(blocks_detail))
  |> result.map(json.object)
}
