//// Exact Google-published Priority PayGo model/location compatibility.
//// This does not validate project entitlement or promise actual priority
//// serving; Google enforces access and a response reports the tier used.

import albedo/harness/sdk/extension
import gleam/list

/// Model IDs listed on Google's Priority PayGo page, paired with locations
/// documented on each model's page. Models omitted here are not inferred.
const models = [
  #("gemini-4-argon", ["global", "us", "eu"]),
  #("gemini-4-argon-cyber-permissive", ["global", "us", "eu"]),
  #("gemini-3.8-flash-cyber", ["global", "us"]),
  #("gemini-3.8-flash", ["global", "us", "eu"]),
  #("gemini-3.7-flash", ["global", "us", "eu"]),
  #("gemini-3.6-flash", ["global", "us", "eu"]),
  #("gemini-3.5-flash-lite", ["global", "us", "eu"]),
  #("gemini-3.1-flash-lite-image", ["global"]),
  #("gemini-3-pro-image", ["global"]),
  #("gemini-nano-banana-2.1", ["global"]),
  #("gemini-3.1-flash-image", ["global", "us", "eu"]),
  #("gemini-3.5-flash", ["global", "us", "eu"]),
  #("gemini-3.1-flash-lite", ["global", "us", "eu"]),
  #("gemini-3.1-pro-preview", ["global"]),
  #("gemini-3-flash-preview", ["global"]),
  #("gemini-2.5-pro", ["global"]),
  #("gemini-2.5-flash", ["global"]),
  #("gemini-2.5-flash-lite", ["global"]),
]

/// Whether the official supported-model list and that model's location table
/// cover this exact request pair.
pub fn supports(model: String, location: String) -> Bool {
  case list.find(models, fn(entry) { entry.0 == model }) {
    Ok(#(_, locations)) -> list.contains(locations, location)
    Error(_) -> False
  }
}

pub fn fast_mode(model: String, location: String) -> extension.FastMode {
  case supports(model, location) {
    True ->
      extension.FastAvailable(
        "priority",
        "https://cloud.google.com/vertex-ai/generative-ai/docs/priority-paygo (documented model/location compatibility; Google enforces project access and capacity; actual tier is usageMetadata.trafficType)",
      )
    False ->
      extension.FastUnavailable(
        "Google Priority PayGo is not documented for this model and endpoint",
      )
  }
}
