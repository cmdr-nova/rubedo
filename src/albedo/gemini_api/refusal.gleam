//// Google API failures, `{"error": {"code", "message", "status",
//// "details"}}`, read once into `types.Refused`. Vertex and Cloud Code Assist
//// share them; Antigravity reads its own account details on top.

import albedo/openai_api/refusal
import albedo/openai_api/types.{type Error, type Refusal}
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option, None, Some}

/// An HTTP failure with a Google error body.
pub fn http(status: Int, body: String) -> Error {
  let said = refusal.parse_said(body)
  types.Refused(
    refusal.named(status, reason(said.names)),
    Some(status),
    option.unwrap(said.message, body),
  )
}

/// An `error` object inside a stream chunk.
pub fn event(value: Dynamic, fallback: String) -> Error {
  let said = refusal.event_said(value)
  types.Refused(
    option.unwrap(reason(said.names), types.Failed),
    None,
    option.unwrap(said.message, fallback),
  )
}

/// A response Google blocked for its content, naming the policy.
pub fn blocked(reason: String) -> Error {
  types.Refused(
    types.ContentRefused(Some(reason)),
    None,
    "request blocked by Google (" <> reason <> ")",
  )
}

fn reason(names: List(String)) -> Option(Refusal) {
  list.find_map(names, fn(name) {
    case name {
      "UNAUTHENTICATED" -> Ok(types.CredentialRejected)
      "PERMISSION_DENIED" -> Ok(types.AccountBlocked(types.NotEntitled))
      "RESOURCE_EXHAUSTED" ->
        Ok(types.RateLimited(types.RateLimit(None, None, None)))
      "UNAVAILABLE" | "DEADLINE_EXCEEDED" -> Ok(types.Unavailable)
      "INTERNAL" | "UNKNOWN" -> Ok(types.Failed)
      "INVALID_ARGUMENT" | "FAILED_PRECONDITION" | "NOT_FOUND" ->
        Ok(types.Rejected)
      _ -> Error(Nil)
    }
  })
  |> option.from_result
}
