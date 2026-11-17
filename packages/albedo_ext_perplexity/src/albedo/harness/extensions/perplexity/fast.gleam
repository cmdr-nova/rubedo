//// Perplexity Agent API's documented paid priority-tier model eligibility.
//// This is API/model compatibility, not account entitlement or serving verification.

import gleam/list

pub const source =
  "Perplexity Agent API models (https://docs.perplexity.ai/docs/agent-api/models); model-tier compatibility only, account entitlement and actual serving remain upstream-controlled"

pub const mode = "priority"

const models = [
  "openai/gpt-6.1-sol",
  "openai/gpt-6-astra",
  "openai/gpt-6-sol",
  "openai/gpt-6-luna",
  "openai/gpt-5.6-sol",
  "openai/gpt-5.6-terra",
  "openai/gpt-5.6-luna",
  "openai/gpt-5.5",
]

pub fn supports(model: String) -> Bool {
  list.contains(models, model)
}
