// Each wire's error vocabulary maps onto the refusals rotation and retries
// decide on; a fake provider in E2E speaks only one dialect at a time.
import albedo_gemini/refusal
import albedo_model.{Refused} as types
import gleam/option.{None, Some}

// Claude behind Vertex and Cloud Code Assist takes 30 MB a request, and a
// session's images reach it long before its window.
pub fn a_body_over_googles_byte_limit_is_a_request_too_long_test() -> Nil {
  let message = "The message size (34433569 bytes) exceeds 30.000MB limit."
  let body =
    "{\"error\":{\"code\":400,\"status\":\"FAILED_PRECONDITION\",\"message\":\""
    <> message
    <> "\"}}"
  assert refusal.http(400, body)
    == Refused(types.ContextTooLong, Some(400), message)
}

// Gemini's token-window 400 names the count, not a body size; it is the same
// request-too-long refusal, so compaction and image shedding retry it.
pub fn a_token_count_over_the_window_is_a_request_too_long_test() -> Nil {
  let message =
    "The input token count exceeds the maximum number of tokens allowed 1048576."
  let body =
    "{\"error\":{\"code\":400,\"status\":\"INVALID_ARGUMENT\",\"message\":\""
    <> message
    <> "\"}}"
  assert refusal.http(400, body)
    == Refused(types.ContextTooLong, Some(400), message)
}

pub fn other_failed_preconditions_stay_rejected_test() -> Nil {
  let body =
    "{\"error\":{\"code\":400,\"status\":\"FAILED_PRECONDITION\",\"message\":\"billing disabled\"}}"
  assert refusal.http(400, body)
    == Refused(types.Rejected, Some(400), "billing disabled")
}

pub fn google_exhaustion_is_an_unattributed_limit_test() -> Nil {
  let body =
    "{\"error\":{\"code\":429,\"status\":\"RESOURCE_EXHAUSTED\",\"message\":\"try later\"}}"
  assert refusal.http(429, body)
    == Refused(
      types.RateLimited(types.RateLimit(None, None, None)),
      Some(429),
      "try later",
    )
}
