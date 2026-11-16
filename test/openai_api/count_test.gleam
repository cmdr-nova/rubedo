//// The bodies count endpoints take carry what the model reads and nothing
//// that only steers generation, which those endpoints refuse.

import albedo/harness/extensions/anthropic_api/wire as anthropic_wire
import albedo/openai_api
import albedo/openai_api/count
import albedo/openai_api/types
import gleam/json
import gleam/option.{Some}
import gleam/string

fn sample() -> types.Request {
  types.Request(
    ..openai_api.request("model-a", [types.User("hello")]),
    instructions: Some("be brief"),
    max_output_tokens: Some(4096),
  )
}

pub fn responses_count_body_reads_like_the_request_without_generation_test() -> Nil {
  let assert Ok(body) = count.responses_body(sample())
  let body = json.to_string(body)
  assert string.contains(body, "\"model\":\"model-a\"")
  assert string.contains(body, "\"instructions\":\"be brief\"")
  assert string.contains(body, "hello")
  assert !string.contains(body, "max_output_tokens")
  assert !string.contains(body, "\"stream\"")
  assert !string.contains(body, "\"store\"")
}

pub fn messages_count_body_has_no_output_limit_or_stream_test() -> Nil {
  let assert Ok(body) = anthropic_wire.count_body(sample())
  let body = json.to_string(body)
  assert string.contains(body, "\"model\":\"model-a\"")
  assert string.contains(body, "be brief")
  assert !string.contains(body, "max_tokens")
  assert !string.contains(body, "\"stream\"")
}
