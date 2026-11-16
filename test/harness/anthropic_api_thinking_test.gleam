//// Gateways name Claude models in their own spellings. The thinking mode and
//// catalog facts must follow the model behind the alias, which an E2E gateway
//// fixture cannot enumerate.

import albedo/harness/extensions/anthropic_api/thinking
import albedo/openai_api
import albedo/openai_api/types
import gleam/json
import gleam/option.{Some}
import gleam/string

pub fn aliases_name_the_claude_model_behind_them_test() -> Nil {
  assert thinking.claude_id("anthropic/claude-sonnet-4-6")
    == "claude-sonnet-4-6"
  assert thinking.claude_id("us.anthropic.claude-opus-4-5-20251101-v1:0")
    == "claude-opus-4-5-20251101-v1:0"
  assert thinking.claude_id("Claude-Sonnet-4-6@20260101") == "claude-sonnet-4-6"
  assert thinking.claude_id("glm-4.6") == "glm-4.6"
}

pub fn an_alias_gets_the_thinking_mode_of_its_model_test() -> Nil {
  let adaptive = [types.Low, types.Medium, types.High]
  // A Vertex date suffix is not a minor version: 4.6 stays adaptive.
  assert thinking.supported_efforts("claude-sonnet-4-6@20260101", [])
    == adaptive
  assert thinking.supported_efforts("us.anthropic.claude-sonnet-4-6-v1:0", [])
    == adaptive
  // Opus 4.5 budgets its thinking and takes an output effort.
  assert thinking.supported_efforts("anthropic/claude-opus-4-5", [])
    == [types.Low, types.Medium, types.High]
  assert thinking.supported_efforts("anthropic/claude-sonnet-4-5", [])
    == [
      types.Minimal,
      types.Low,
      types.Medium,
      types.High,
      types.XHigh,
      types.Max,
    ]
  assert thinking.supported_efforts("glm-4.6", []) == []
}

/// A level the model does not take is sent as the nearest one it does, and
/// an alias without a thinking mode is sent without one.
pub fn an_effort_is_sent_as_the_nearest_level_the_model_takes_test() -> Nil {
  let fields = fn(model, effort) {
    let base = openai_api.request(model, [types.User("hi")])
    types.Request(
      ..base,
      max_output_tokens: Some(64_000),
      options: types.Options(..base.options, effort: Some(effort)),
    )
    |> thinking.fields
  }
  let assert Ok(opus) = fields("anthropic/claude-opus-4-5", types.Max)
  assert string.contains(
    json.to_string(json.object(opus)),
    "\"output_config\":{\"effort\":\"high\"}",
  )
  assert fields("glm-4.6", types.Medium) == Ok([])
}
