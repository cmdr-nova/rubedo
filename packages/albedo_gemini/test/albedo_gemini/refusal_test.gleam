// Each wire's error vocabulary maps onto the refusals rotation and retries
// decide on; a fake provider in E2E speaks only one dialect at a time.
import albedo_gemini/refusal
import albedo_model.{Refused} as types
import gleam/option.{None, Some}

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
