// Each wire's error vocabulary maps onto the refusals rotation and retries
// decide on; a fake provider in E2E speaks only one dialect at a time.
import albedo_anthropic/refusal
import albedo_model.{Refused} as types
import gleam/option.{Some}

pub fn anthropic_overload_is_unavailable_test() -> Nil {
  let body =
    "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}"
  assert refusal.http(529, body)
    == Refused(types.Unavailable, Some(529), "Overloaded")
}
