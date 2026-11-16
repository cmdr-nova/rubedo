//// Priority PayGo uses documented Vertex headers, which the OpenAI-shaped
//// E2E fake cannot verify because it never reaches Google's native endpoint.
//// These offline tests catch wire-policy regressions without credentials.

import albedo/harness/extensions/vertex/fast
import albedo/harness/extensions/vertex/wire
import albedo/harness/sdk/token_count
import albedo_model as types
import albedo_openai
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

fn request(model: String) -> types.Request {
  types.Request(model, None, [types.User("hi")], [], Some(32), types.defaults)
}

fn header(headers: List(#(String, String)), name: String) -> Option(String) {
  list.find(headers, fn(item) { item.0 == name })
  |> result.map(fn(item) { item.1 })
  |> option.from_result
}

pub fn priority_mode_sends_priority_only_headers_for_documented_model_and_endpoint_test() -> Nil {
  let assert Ok(albedo_openai.Exchange(url: url, headers: headers, ..)) =
    wire.encode_for_mode(
      "token",
      "project",
      "us",
      request("gemini-3.8-flash"),
      True,
    )
  assert string.starts_with(url, "https://aiplatform.us.rep.googleapis.com/")
  assert header(headers, "X-Vertex-AI-LLM-Shared-Request-Type")
    == Some("priority")
  assert header(headers, "X-Vertex-AI-LLM-Request-Type") == Some("shared")
}

pub fn normal_mode_keeps_priority_headers_absent_test() -> Nil {
  let assert Ok(albedo_openai.Exchange(headers: headers, ..)) =
    wire.encode("token", "project", "us-central1", request("gemini-2.5-flash"))
  assert header(headers, "X-Vertex-AI-LLM-Shared-Request-Type") == None
  assert header(headers, "X-Vertex-AI-LLM-Request-Type") == None
  let assert Ok(normal) =
    wire.encode("token", "project", "us", request("gemini-3.8-flash"))
  let assert Ok(priority) =
    wire.encode_for_mode(
      "token",
      "project",
      "us",
      request("gemini-3.8-flash"),
      True,
    )
  assert normal.url == priority.url
  assert normal.body == priority.body
  assert header(normal.headers, "X-Vertex-AI-LLM-Shared-Request-Type") == None
  assert header(normal.headers, "X-Vertex-AI-LLM-Request-Type") == None
  assert wire.endpoint("eu") == "https://aiplatform.eu.rep.googleapis.com"
}

pub fn priority_mode_rejects_undocumented_model_and_endpoint_pairs_test() -> Nil {
  assert fast.supports("gemini-2.5-flash", "global")
  assert fast.supports("gemini-4-argon", "eu")
  assert fast.supports("gemini-3.8-flash", "eu")
  assert !fast.supports("gemini-3.8-flash-cyber", "eu")
  assert fast.supports("gemini-3.1-pro-preview", "global")
  assert !fast.supports("gemini-3.1-pro-preview", "us")
  assert !fast.supports("gemini-2.5-flash", "us-central1")
  assert !fast.supports("gemini-3.8-flash", "us-central1")
  assert !fast.supports("gemini-4-pro", "global")
  let assert Error(_) =
    wire.encode_for_mode(
      "token",
      "project",
      "eu",
      request("gemini-3.8-flash-cyber"),
      True,
    )
  Nil
}

pub fn count_asks_the_models_count_tokens_with_the_prompt_alone_test() -> Nil {
  let model =
    types.Request(
      ..request("gemini-3.8-flash"),
      instructions: Some("be brief"),
      tools: [
        types.Tool(
          "read",
          "reads",
          json.object([#("type", json.string("object"))]),
          False,
        ),
      ],
    )
  let token_count.Endpoint(url, headers, field, _, absence) =
    wire.count_endpoint("token", "project", "us-central1", model)
  assert url
    == "https://us-central1-aiplatform.googleapis.com/v1/projects/project/locations/us-central1/publishers/google/models/gemini-3.8-flash:countTokens"
  assert header(headers, "authorization") == Some("Bearer token")
  assert field == ["totalTokens"]
  assert absence == token_count.NotFound

  let assert Ok(body) = wire.count_body(model)
  let text = json.to_string(body)
  assert string.contains(text, "\"contents\"")
  assert string.contains(text, "hi")
  assert string.contains(text, "\"systemInstruction\"")
  assert string.contains(text, "\"functionDeclarations\"")
  // A count takes the prompt, not how it is generated.
  assert !string.contains(text, "generationConfig")
  assert !string.contains(text, "toolConfig")
  assert !string.contains(text, "maxOutputTokens")
}

pub fn count_refuses_a_model_that_is_not_gemini_test() -> Nil {
  let assert Error(types.InvalidRequest(_)) =
    wire.count_body(request("claude-sonnet-5"))
  Nil
}
