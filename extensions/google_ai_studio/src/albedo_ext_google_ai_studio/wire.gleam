//// Gemini Developer API routes and API-key headers. Request projection,
//// streaming reduction and portable replay stay with the shared Gemini codec.

import albedo_gemini/refusal as gemini_refusal
import albedo_gemini/request as gemini_request
import albedo_gemini/stream
import albedo_model as types
import albedo_openai
import albedo_openai/catalog
import albedo_sdk/network_context
import albedo_sdk/token_count
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/uri

pub fn stream(
  client: albedo_openai.Client,
  request: types.Request,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  use exchange <- result.try(encode(client, request))
  albedo_openai.exchange(
    exchange,
    network_context.transport(),
    stream.reducer(),
    on_event,
  )
}

fn encode(
  client: albedo_openai.Client,
  request: types.Request,
) -> Result(albedo_openai.Exchange, types.Error) {
  use _ <- result.try(albedo_openai.validate_client(client))
  use id <- result.try(model_id(request.model))
  use body <- result.try(gemini_request.encode_body(request))
  Ok(albedo_openai.Exchange(
    model_url(client, id) <> ":streamGenerateContent?alt=sse",
    [#("accept", "text/event-stream"), ..headers(client)],
    body,
    client.timeout_ms,
    None,
    client.max_event_bytes,
    True,
    http_refusal,
  ))
}

/// The Developer API counts the generateContent request under its named
/// wrapper, including the model, system instruction and tools.
pub fn count(
  client: albedo_openai.Client,
  request: types.Request,
) -> Result(Int, types.Error) {
  use _ <- result.try(albedo_openai.validate_client(client))
  use id <- result.try(model_id(request.model))
  use fields <- result.try(gemini_request.count_fields(request))
  let body =
    json.object([
      #(
        "generateContentRequest",
        json.object([#("model", json.string("models/" <> id)), ..fields]),
      ),
    ])
  token_count.ask(
    token_count.Endpoint(
      model_url(client, id) <> ":countTokens",
      [#("accept", "application/json"), ..headers(client)],
      ["totalTokens"],
      http_refusal,
      token_count.NotFound,
    ),
    body,
  )
}

fn headers(client: albedo_openai.Client) -> List(#(String, String)) {
  [
    #("x-goog-api-key", client.api_key),
    #("content-type", "application/json"),
  ]
}

fn model_url(client: albedo_openai.Client, id: String) -> String {
  catalog.root(client.base_url) <> "/models/" <> uri.percent_encode(id)
}

fn model_id(model: String) -> Result(String, types.Error) {
  case model {
    "" | "models/" ->
      Error(types.InvalidRequest("A Gemini model ID is required"))
    "models/" <> id -> Ok(id)
    id -> Ok(id)
  }
}

// The Developer API can reject a key with HTTP 400 INVALID_ARGUMENT. Only
// Google's typed ErrorInfo distinguishes it from a malformed request.
fn http_refusal(status: Int, body: String) -> types.Error {
  let error = gemini_refusal.http(status, body)
  case error {
    types.Refused(_, at, detail) -> {
      let details =
        json.parse(
          body,
          decode.at(["error", "details"], decode.list(decode.dynamic)),
        )
      case list.any(result.unwrap(details, []), invalid_key) {
        True -> types.Refused(types.CredentialRejected, at, detail)
        False -> error
      }
    }
    _ -> error
  }
}

fn invalid_key(detail: Dynamic) -> Bool {
  let info =
    decode.run(detail, {
      use kind <- decode.field("@type", decode.string)
      use code <- decode.field("reason", decode.string)
      decode.success(#(kind, code))
    })
  case info {
    Ok(#("type.googleapis.com/google.rpc.ErrorInfo", "API_KEY_INVALID")) -> True
    _ -> False
  }
}
