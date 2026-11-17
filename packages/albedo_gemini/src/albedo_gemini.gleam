//// Encode provider-neutral requests for the Google generateContent wire.
//// Streaming reducers and provider-specific encoding options live in submodules.

import albedo_gemini/request
import albedo_model
import gleam/string_tree.{type StringTree}

/// Encode a request body without provider-specific options.
pub fn encode_body(
  value: albedo_model.Request,
) -> Result(StringTree, albedo_model.Error) {
  request.encode_body(value)
}
