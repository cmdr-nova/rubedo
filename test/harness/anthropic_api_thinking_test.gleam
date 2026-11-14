//// Gateways name Claude models in their own spellings. The thinking mode and
//// catalog facts must follow the model behind the alias, which an E2E gateway
//// fixture cannot enumerate.

import albedo/harness/extensions/anthropic_api/thinking

pub fn aliases_name_the_claude_model_behind_them_test() -> Nil {
  assert thinking.claude_id("anthropic/claude-sonnet-4-6")
    == "claude-sonnet-4-6"
  assert thinking.claude_id("us.anthropic.claude-opus-4-5-20251101-v1:0")
    == "claude-opus-4-5-20251101-v1:0"
  assert thinking.claude_id("Claude-Sonnet-4-6@20260101") == "claude-sonnet-4-6"
  assert thinking.claude_id("glm-4.6") == "glm-4.6"
}

pub fn an_alias_gets_the_thinking_mode_of_its_model_test() -> Nil {
  let adaptive = ["low", "medium", "high"]
  // A Vertex date suffix is not a minor version: 4.6 stays adaptive.
  assert thinking.supported_efforts("claude-sonnet-4-6@20260101", [])
    == adaptive
  assert thinking.supported_efforts("us.anthropic.claude-sonnet-4-6-v1:0", [])
    == adaptive
  // Opus 4.5 budgets its thinking and takes an output effort.
  assert thinking.supported_efforts("anthropic/claude-opus-4-5", [])
    == ["low", "medium", "high"]
  assert thinking.supported_efforts("anthropic/claude-sonnet-4-5", [])
    == ["minimal", "low", "medium", "high", "xhigh", "max"]
  assert thinking.supported_efforts("glm-4.6", []) == []
}
