//// Canonical native endpoints cannot be redirected to the E2E fake. These
//// offline tests exercise the production attempt guard and both wire encodings.

import albedo/harness/extensions/openai/fast
import albedo/openai_api/request
import albedo/openai_api/types
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}
import gleam/string_tree

pub fn actual_attempt_gate_sets_and_clears_tier_without_changing_effort_test() -> Nil {
  let base =
    types.Request(
      "gpt-6.1-sol",
      None,
      [types.User("hello")],
      [],
      None,
      types.Options(..types.defaults, effort: Some(types.High)),
    )
  let assert Ok(enabled) =
    fast.request_for_mode("https://api.openai.com/v1", base, True)
  assert enabled.model == base.model
  assert enabled.options.effort == base.options.effort
  assert enabled.options.service_tier == Some("fast")
  let assert Ok(responses) = request.encode(types.Responses, enabled)
  let assert Ok(chat) = request.encode(types.ChatCompletions, enabled)
  let decoder = decode.at(["service_tier"], decode.string)
  assert json.parse(string_tree.to_string(responses), decoder) == Ok("fast")
  assert json.parse(string_tree.to_string(chat), decoder) == Ok("fast")
  let assert Ok(disabled) =
    fast.request_for_mode("https://api.openai.com/v1", enabled, False)
  assert disabled == base
  let assert Error(_) =
    fast.request_for_mode("https://api.openai.com.evil/v1", base, True)
  let assert Error(_) =
    fast.request_for_mode(
      "https://api.openai.com/v1",
      types.Request(..base, model: "gpt-6.1-sol-unverified"),
      True,
    )
  Nil
}

pub fn only_canonical_openai_v1_endpoint_supports_fast_test() -> Nil {
  assert fast.supports("gpt-6.1-sol", "https://api.openai.com/v1")
  assert fast.supports("gpt-6.1-sol", "https://api.openai.com/v1/")
  assert !fast.supports("gpt-6.1-sol", "https://api.openai.com/v1//")
  assert !fast.supports("gpt-6.1-sol", "https://api.openai.com/v1?x=1")
  assert !fast.supports("gpt-6.1-sol", "https://api.openai.com/v1.evil")
  assert !fast.supports("gpt-6.1-sol", "https://api.openai.com.evil/v1")
  assert !fast.supports("gpt-6.1-sol", "https://user@api.openai.com/v1")
  assert !fast.supports("gpt-6.1-sol", "http://api.openai.com/v1")
  assert !fast.supports("gpt-6.1-sol", "https://api.openai.com:443/v1")
}

pub fn model_eligibility_is_exact_not_prefix_based_test() -> Nil {
  assert fast.supports("gpt-4o-2024-05-13", "https://api.openai.com/v1")
  assert fast.supports("o4-mini", "https://api.openai.com/v1")
  assert !fast.supports("gpt-4o-2024-11-20", "https://api.openai.com/v1")
  assert !fast.supports("gpt-5.1-codex", "https://api.openai.com/v1")
  assert !fast.supports("gpt-6.1-sol-preview", "https://api.openai.com/v1")
  assert !fast.supports("gpt-4o-finetune", "https://api.openai.com/v1")
  assert !fast.supports("text-embedding-3-large", "https://api.openai.com/v1")
}
