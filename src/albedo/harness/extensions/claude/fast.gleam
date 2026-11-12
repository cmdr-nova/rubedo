//// Anthropic Fast-mode model compatibility. This is not account entitlement
//// verification: Anthropic exposes no corresponding Models API capability.

import albedo/harness/sdk/extension
import albedo/harness/sdk/profiles as configuration
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}

fn api_key_field() -> decode.Decoder(String) {
  decode.optional_field("apiKey", "", decode.string, decode.success)
}

/// Exact documented API model ids only; aliases and dated snapshots fail closed.
pub fn for_model(model: String) -> Option(String) {
  case model {
    "claude-opus-5-5" -> Some("fast")
    "claude-opus-5" | "claude-opus-4-8" -> Some("fast")
    _ -> None
  }
}

/// Report documented compatibility only for Console API-key profiles. The
/// upstream still enforces Console org tier and preview enrollment; no account
/// access is claimed or checked here.
pub fn check(context: extension.ModelContext) -> extension.FastMode {
  case configuration.settings(context.home, context.profile, api_key_field()) {
    Ok(key) if key != "" ->
      case for_model(context.model) {
        Some(_) ->
          extension.FastAvailable(
            "fast",
            "Anthropic Messages Fast mode; https://platform.claude.com/docs/en/build-with-claude/fast-mode (model compatibility only; Console tier/enrollment enforced upstream)",
          )
        None ->
          extension.FastUnavailable(
            "Anthropic Fast mode is documented only for exact Opus 5.5 GA, Opus 5, and Opus 4.8 model ids",
          )
      }
    Ok(_) ->
      extension.FastUnavailable(
        "Only Console API-key Fast mode is implemented; Claude Code OAuth is not enabled by this adapter",
      )
    Error(_) ->
      extension.FastUnknown(
        "could not read the Claude profile API-key setting to determine authentication mode",
      )
  }
}
