//// Grace expiry and stale connection timers cannot be placed reliably by E2E.
//// These boundaries must preserve an unreachable kernel until evidence permits
//// retirement, without letting an earlier timer consume a later attempt.

import albedo/harness/extensions/python/recovery
import gleam/option.{None, Some}
import gleeunit/should

pub fn remote_disconnect_uses_grace_instead_of_local_attempt_budget_test() -> Nil {
  recovery.reattach(recovery.Remote, 100, Some(500), 499)
  |> should.equal(recovery.AttachAgain)
  recovery.reattach(recovery.Remote, 0, Some(500), 500)
  |> should.equal(recovery.Expire)
  recovery.reattach(recovery.Local, 40, None, 0)
  |> should.equal(recovery.Orphan)
  recovery.reattach(recovery.Local, 39, None, 0)
  |> should.equal(recovery.AttachAgain)
}

pub fn repeated_losses_do_not_extend_remote_grace_test() -> Nil {
  let deadline = recovery.lost_at(recovery.Remote, None, 20, 100)
  recovery.lost_at(recovery.Remote, deadline, 20, 1000)
  |> should.equal(deadline)
  recovery.lost_at(recovery.Local, None, 20, 100) |> should.equal(None)
}

pub fn local_evidence_preserves_busy_or_stopped_processes_test() -> Nil {
  recovery.confirmed_gone(recovery.Local, True) |> should.be_false
  recovery.confirmed_gone(recovery.Local, False) |> should.be_true
  recovery.no_hello(recovery.Busy) |> should.equal(recovery.AwaitHello)
  recovery.no_hello(recovery.Stopped) |> should.equal(recovery.RetryConnection)
  recovery.no_hello(recovery.Gone) |> should.equal(recovery.ConfirmLoss)
  recovery.hello_deadline(recovery.Local, True, 100, 200) |> should.equal(100)
  recovery.hello_deadline(recovery.Remote, True, 100, 200) |> should.equal(200)
}

pub fn timer_must_identify_the_current_disconnected_attempt_test() -> Nil {
  recovery.accepts_timer(recovery.ReattachTimer(Some(2), False), 1)
  |> should.be_false
  recovery.accepts_timer(recovery.ReattachTimer(Some(2), True), 2)
  |> should.be_false
  recovery.accepts_timer(recovery.ReattachTimer(None, False), 2)
  |> should.be_false
  recovery.accepts_timer(recovery.ReattachTimer(Some(2), False), 2)
  |> should.be_true
}
