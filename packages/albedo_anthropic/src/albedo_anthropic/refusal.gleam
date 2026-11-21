//// Anthropic Messages failures, `{"type": "error", "error": {"type",
//// "message"}}`, read once into `types.Refused`. Claude, the Anthropic API,
//// Bedrock's Messages route and gateways that speak Messages share them.

import albedo_model.{type Error, type Refusal} as types
import albedo_model/refusal
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option, None, Some}

/// An HTTP failure with an Anthropic error body.
pub fn http(status: Int, body: String) -> Error {
  let said = refusal.parse_said(body)
  types.Refused(
    refusal.named(status, reason(said.names)),
    Some(status),
    option.unwrap(said.message, body),
  )
}

/// A stream's `error` event.
pub fn event(value: Dynamic) -> Error {
  let said = refusal.event_said(value)
  types.Refused(
    option.unwrap(reason(said.names), types.Failed),
    None,
    option.unwrap(said.message, "Anthropic stream error"),
  )
}

fn reason(names: List(String)) -> Option(Refusal) {
  list.find_map(names, fn(name) {
    case name {
      "authentication_error" -> Ok(types.CredentialRejected)
      "permission_error" -> Ok(types.AccountBlocked(types.NotEntitled))
      "billing_error" -> Ok(types.AccountBlocked(types.OutOfCredit))
      "rate_limit_error" ->
        Ok(types.RateLimited(types.RateLimit(None, None, None)))
      "overloaded_error" -> Ok(types.Unavailable)
      "api_error" -> Ok(types.Failed)
      "request_too_large" -> Ok(types.ContextTooLong)
      "invalid_request_error" | "not_found_error" -> Ok(types.Rejected)
      _ -> Error(Nil)
    }
  })
  |> option.from_result
}
