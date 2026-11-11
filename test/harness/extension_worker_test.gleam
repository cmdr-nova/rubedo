//// Deterministic process gates exercise preparer/runtime death around readiness
//// and adoption. E2E cannot stop these processes at those mailbox boundaries.

import gleeunit/should

@external(erlang, "albedo_extension_worker_test_support", "ownership")
fn ownership() -> Bool

@external(erlang, "albedo_extension_worker_test_support", "startup_failures")
fn startup_failures() -> Bool

pub fn ownership_and_adoption_preserve_lifetime_and_event_order_test() -> Nil {
  ownership() |> should.be_true
}

pub fn startup_failure_confirms_death_and_discards_readiness_test() -> Nil {
  startup_failures() |> should.be_true
}
