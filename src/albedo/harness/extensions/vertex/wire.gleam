//// Albedo requests as Vertex AI `streamGenerateContent` exchanges.
//// The body is the shared Gemini one; the host, path, OAuth token and
//// Priority PayGo headers are Vertex's own.

import albedo/gemini_api/refusal
import albedo/gemini_api/request as gemini_request
import albedo/gemini_api/stream
import albedo/harness/extensions/vertex/fast as vertex_fast
import albedo/openai_api
import albedo/openai_api/types.{type Error, type Request, InvalidRequest}
import gleam/bool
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
  openai_api.exchange(exchange, stream.reducer(), on_event)
}

pub fn encode(
  token: String,
  project: String,
  location: String,
  request: Request,
) -> Result(openai_api.Exchange, Error) {
  encode_for_mode(token, project, location, request, False)
}

/// Priority-only mode bypasses provisioned throughput, as Google documents.
pub fn encode_for_mode(
  token: String,
  project: String,
  location: String,
  request: Request,
  fast: Bool,
) -> Result(openai_api.Exchange, Error) {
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
  Ok(openai_api.Exchange(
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

/// Global and US/EU multi-region endpoints are not region-prefixed hosts.
pub fn endpoint(location: String) -> String {
  case location {
    "global" -> "https://aiplatform.googleapis.com"
    "us" -> "https://aiplatform.us.rep.googleapis.com"
    "eu" -> "https://aiplatform.eu.rep.googleapis.com"
    _ -> "https://" <> location <> "-aiplatform.googleapis.com"
  }
}
