// Each wire's error vocabulary maps onto the refusals rotation and retries
// decide on; a fake provider in E2E speaks only one dialect at a time.
import albedo_anthropic/refusal
import albedo_model.{Refused} as types
import gleam/option.{Some}

pub fn a_body_over_the_request_size_limit_is_a_request_too_long_test() -> Nil {
  let body =
    "{\"type\":\"error\",\"error\":{\"type\":\"request_too_large\",\"message\":\"Request exceeds the maximum allowed number of bytes.\"}}"
  assert refusal.http(413, body)
    == Refused(
      types.ContextTooLong,
      Some(413),
      "Request exceeds the maximum allowed number of bytes.",
    )
}

pub fn anthropic_overload_is_unavailable_test() -> Nil {
  let body =
    "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}"
  assert refusal.http(529, body)
    == Refused(types.Unavailable, Some(529), "Overloaded")
}
