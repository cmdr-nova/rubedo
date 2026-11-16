//// Bedrock's CountTokens operation, `POST /model/{model}/count-tokens` on
//// bedrock-runtime, signed or bearer-authenticated like the model calls.
//// The model's input is a Converse request or a Claude InvokeModel body,
//// whichever API the profile speaks, and the answer is `inputTokens`.

import albedo/anthropic_api/refusal
import albedo/harness/extensions/bedrock/converse_wire
import albedo/harness/extensions/bedrock/sigv4
import albedo/harness/extensions/bedrock/wire
import albedo/harness/sdk/token_count
import albedo/openai_api/types.{type Error, type Request}
import gleam/bool
import gleam/json.{type Json}
import gleam/result
import gleam/string

/// Bedrock's count of `request`, through the same API the profile sends it on.
pub fn ask(
  auth: wire.Auth,
  base_url: String,
  now: Int,
  api: String,
  request: Request,
) -> Result(Int, Error) {
  use input <- result.try(case api {
    "converse" -> converse_wire.count_input(request)
    _ -> wire.count_input(request)
  })
  let body = json.object([#("input", input)])
  use endpoint <- result.try(endpoint(auth, base_url, now, request.model, body))
  token_count.ask(endpoint, body)
}

/// Where and how a count of `body` for `model` is asked, with the credential
/// applied to that exact body.
pub fn endpoint(
  auth: wire.Auth,
  base_url: String,
  now: Int,
  model: String,
  body: Json,
) -> Result(token_count.Endpoint, Error) {
  use #(host, region, service) <- result.try(wire.target(base_url))
  use <- bool.guard(
    service != "bedrock",
    Error(types.Unsupported(
      "CountTokens is a bedrock-runtime operation; this endpoint is not one",
    )),
  )
  let path = "/model/" <> converse_wire.path_segment(model) <> "/count-tokens"
  use headers <- result.map(case auth {
    wire.Bearer(key) ->
      case
        key == "" || string.contains(key, "\r") || string.contains(key, "\n")
      {
        True -> Error(types.InvalidRequest("invalid Bedrock bearer token"))
        False ->
          Ok([
            #("content-type", "application/json"),
            #("authorization", "Bearer " <> key),
          ])
      }
    wire.SigV4(credentials) ->
      Ok(sigv4.headers_for_path(
        credentials,
        region,
        service,
        host,
        now,
        path,
        json.to_string(body),
      ))
  })
  token_count.Endpoint(
    "https://" <> host <> path,
    [#("accept", "application/json"), ..headers],
    ["inputTokens"],
    refusal.http,
    token_count.NotFound,
  )
}
