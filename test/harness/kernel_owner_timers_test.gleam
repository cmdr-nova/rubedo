//// A timer message of the kernel port owner acts only when it is the one the
//// owner armed. A stale reattach spends a try or starts a second attach after
//// a later loss, and a stale backstop kill ends a kernel whose cell was
//// backgrounded again. E2E cannot make a timer fire at a chosen moment, so
//// these drive the real loop with a hand-built state.

@external(erlang, "albedo_owner_timers_support", "stale_reattach_is_ignored")
fn stale_reattach_is_ignored() -> #(Bool, Bool)

@external(erlang, "albedo_owner_timers_support", "stale_backstop_kill_is_ignored")
fn stale_backstop_kill_is_ignored() -> Bool

pub fn a_reattach_nobody_armed_does_not_spend_a_try_test() -> Nil {
  let #(ignored, honoured) = stale_reattach_is_ignored()
  assert ignored
  assert honoured
}

pub fn a_backstop_kill_for_an_earlier_backgrounding_is_ignored_test() -> Nil {
  assert stale_backstop_kill_is_ignored()
}

@external(erlang, "albedo_owner_timers_support", "remote_grace_settles_waiter")
fn remote_grace_settles_waiter() -> Bool

pub fn expired_remote_grace_settles_waiter_without_a_new_connection_test() -> Nil {
  assert remote_grace_settles_waiter()
}
