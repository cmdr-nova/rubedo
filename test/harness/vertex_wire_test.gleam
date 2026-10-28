//// Priority PayGo uses documented Vertex headers, which the OpenAI-shaped
//// E2E fake cannot verify because it never reaches Google's native endpoint.
//// These offline tests catch wire-policy regressions without credentials.

import albedo/harness/extensions/vertex/fast
import albedo/harness/extensions/vertex/wire
import albedo/openai_api
import albedo/openai_api/types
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
  let assert Ok(openai_api.Exchange(url: url, headers: headers, ..)) =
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
  let assert Ok(openai_api.Exchange(headers: headers, ..)) =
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
