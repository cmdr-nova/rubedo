// Each wire's error vocabulary maps onto the refusals rotation and retries
// decide on; a fake provider in E2E speaks only one dialect at a time.
import albedo_model.{Refused} as types
import albedo_model/refusal
import gleam/option.{None, Some}

pub fn openai_quota_is_a_lasting_limit_test() -> Nil {
  let body =
    "{\"error\":{\"type\":\"insufficient_quota\",\"message\":\"You exceeded your current quota\"}}"
  assert refusal.openai(429, body)
    == Refused(
      types.RateLimited(types.RateLimit(Some(types.Lasting), None, None)),
      Some(429),
      "You exceeded your current quota",
    )
}

pub fn openai_unnamed_429_leaves_the_limit_unattributed_test() -> Nil {
  assert refusal.openai(429, "slow down")
    == Refused(
      types.RateLimited(types.RateLimit(None, None, None)),
      Some(429),
      "slow down",
    )
}

pub fn gateway_numeric_codes_read_as_names_test() -> Nil {
  let body =
    "{\"error\":{\"code\":\"Throttling.AllocationQuota\",\"message\":\"Account billing exhausted.\"}}"
  let assert Refused(types.RateLimited(limit), _, _) = refusal.openai(429, body)
  assert limit.limit == Some(types.Lasting)
  let numeric = "{\"error\":{\"code\":500,\"message\":\"boom\"}}"
  assert refusal.openai(500, numeric)
    == Refused(types.Failed, Some(500), "boom")
}

pub fn statuses_alone_keep_their_retry_meaning_test() -> Nil {
  assert refusal.by_status(503) == types.Unavailable
  assert refusal.by_status(529) == types.Unavailable
  assert refusal.by_status(500) == types.Failed
  assert refusal.by_status(401) == types.CredentialRejected
  assert refusal.by_status(400) == types.Rejected
}
