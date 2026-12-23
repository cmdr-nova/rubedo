//// Process-owned model tool restriction. Session configuration and model
//// selection cannot relax a daemon started with this restriction.

import albedo_env
import albedo_sdk/chat_mode
import gleam/option

/// Presence is intentional: even an empty or misspelled value denies tools.
/// Leave the variable unset for the normal model-facts behavior.
pub fn model_tools_off(endpoint: String, model: String) -> Bool {
  option.is_some(albedo_env.lookup("RUBEDO_MODEL_TOOLS_OFF"))
  || chat_mode.tools_off(endpoint, model)
}
