//// Albedo requests as Vertex AI `streamGenerateContent` exchanges.
//// The body is the shared Gemini one; the host, path, OAuth token and
//// Priority PayGo headers are Vertex's own.

import albedo/gemini_api/refusal
import albedo/gemini_api/request as gemini_request
import albedo/gemini_api/stream
import albedo/harness/extensions/vertex/fast as vertex_fast
import albedo/harness/sdk/network_context
import albedo/harness/sdk/token_count
import albedo_model.{type Error, type Request, InvalidRequest} as types
import albedo_openai
import gleam/bool
import gleam/json
import gleam/option.{None}
import gleam/result
import gleam/string

/// Send with the selected credential and endpoint; acquisition stays in the extension.
pub fn stream_for_mode(
  token: String,
  project: String,
  location: String,
  request: Request,
  fast: Bool,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, Error) {
  use exchange <- result.try(encode_for_mode(
    token,
    project,
    location,
    request,
    fast,
  ))
  albedo_openai.exchange(
    exchange,
    network_context.transport(),
    stream.reducer(),
    on_event,
  )
}

pub fn encode(
  token: String,
  project: String,
  location: String,
  request: Request,
) -> Result(albedo_openai.Exchange, Error) {
  encode_for_mode(token, project, location, request, False)
}

/// Priority-only mode bypasses provisioned throughput, as Google documents.
pub fn encode_for_mode(
  token: String,
  project: String,
  location: String,
  request: Request,
  fast: Bool,
) -> Result(albedo_openai.Exchange, Error) {
  use <- bool.guard(
    !string.contains(string.lowercase(request.model), "gemini"),
    Error(InvalidRequest(
      "this Vertex profile serves Gemini models; configure a gemini* model id",
    )),
  )
  use <- bool.guard(
    fast && !vertex_fast.supports(request.model, location),
    Error(InvalidRequest(
      "Google Vertex Priority PayGo is not documented for this model and endpoint",
    )),
  )
  use body <- result.try(gemini_request.encode_body(request))
  let path =
    "/v1/projects/"
    <> project
    <> "/locations/"
    <> location
    <> "/publishers/google/models/"
    <> request.model
    <> ":streamGenerateContent?alt=sse"
  Ok(albedo_openai.Exchange(
    endpoint(location) <> path,
    [
      #("authorization", "Bearer " <> token),
      #("content-type", "application/json"),
      #("accept", "text/event-stream"),
      ..case fast {
        True -> [
          #("X-Vertex-AI-LLM-Shared-Request-Type", "priority"),
          #("X-Vertex-AI-LLM-Request-Type", "shared"),
        ]
        False -> []
      }
    ],
    body,
    120_000,
    None,
    8 * 1024 * 1024,
    True,
    refusal: refusal.http,
  ))
}

/// Vertex counts a request at the model's `:countTokens`, answering
/// `totalTokens`.
pub fn count_endpoint(
  token: String,
  project: String,
  location: String,
  request: Request,
) -> token_count.Endpoint {
  token_count.Endpoint(
    endpoint(location)
      <> "/v1/projects/"
      <> project
      <> "/locations/"
      <> location
      <> "/publishers/google/models/"
      <> request.model
      <> ":countTokens",
    [
      #("authorization", "Bearer " <> token),
      #("content-type", "application/json"),
      #("accept", "application/json"),
    ],
    ["totalTokens"],
    refusal.http,
    token_count.NotFound,
  )
}

/// The request as `:countTokens` takes it: its contents, system instruction
/// and tools at the top level, for the model the path names.
pub fn count_body(request: Request) -> Result(json.Json, Error) {
  use <- bool.guard(
    !string.contains(string.lowercase(request.model), "gemini"),
    Error(InvalidRequest(
      "this Vertex profile serves Gemini models; configure a gemini* model id",
    )),
  )
  gemini_request.count_fields(request) |> result.map(json.object)
}

/// Global and US/EU multi-region endpoints are not region-prefixed hosts.
pub fn endpoint(location: String) -> String {
  case location {
    "global" -> "https://aiplatform.googleapis.com"
    "us" -> "https://aiplatform.us.rep.googleapis.com"
    "eu" -> "https://aiplatform.eu.rep.googleapis.com"
    _ -> "https://" <> location <> "-aiplatform.googleapis.com"
  }
}
