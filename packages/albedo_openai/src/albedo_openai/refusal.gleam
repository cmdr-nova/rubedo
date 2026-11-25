//// OpenAI-compatible wire failure decoding, extending `albedo_model/refusal`
//// with OpenAI-specific safety refusal messages read once at the wire edge.

import albedo_model.{type Error} as types
import albedo_model/refusal as model_refusal
import gleam/dynamic.{type Dynamic}
import gleam/option.{Some}
import gleam/string

/// An HTTP failure from an OpenAI-compatible API.
pub fn http(status: Int, body: String) -> Error {
  classify(model_refusal.openai(status, body))
}

/// An `error` or `response.failed` event inside an OpenAI-compatible stream.
pub fn event(value: Dynamic, fallback: String) -> Error {
  classify(model_refusal.openai_event(value, fallback))
}

fn classify(error: Error) -> Error {
  case error {
    types.Refused(types.Rejected, status, detail)
    | types.Refused(types.Failed, status, detail) ->
      case cyber_risk(detail) {
        True ->
          types.Refused(
            types.ContentRefused(Some("cybersecurity_risk")),
            status,
            detail,
          )
        False -> error
      }
    _ -> error
  }
}

/// OpenAI flags cybersecurity-sensitive prompts on non-Daybreak routes in both
/// `response.failed` / `error` stream events and HTTP refusals.
fn cyber_risk(detail: String) -> Bool {
  let lower = string.lowercase(detail)
  string.contains(lower, "flagged for possible cybersecurity risk")
  || {
    string.contains(lower, "cybersecurity risk")
    && string.contains(lower, "daybreak")
  }
}
