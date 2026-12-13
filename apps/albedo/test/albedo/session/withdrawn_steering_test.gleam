//// The kernel can withdraw a job notice after a running turn takes it but
//// before its steering commit. Drive the worker protocol while the provider
//// waits, so the test sees exactly what the model loop would receive.

import albedo/runtime
import albedo/session
import albedo/storage/mail
import albedo/support/store_fixture
import albedo/support/turn_harness as h
import albedo/support/writer_step
import albedo_model as types
import albedo_sdk/letter
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string

pub fn steering_keeps_only_the_notices_not_withdrawn_before_commit_test() -> Nil {
  let reached = process.new_subject()
  let harness =
    h.start([h.Reply([], h.Waits(reached, h.text_turn("finished")))], [])
  let _ = h.say(harness, "start")
  let assert Ok(release) = process.receive(reached, 20_000)
  let assert Some(run) = h.session_summary(harness).status.run_id
  let ledger = runtime.ledger(harness.host)
  let post = fn(text) {
    let id = mail.new_id()
    let assert Ok(_) =
      mail.post(ledger, id, harness.id, None, "jobs", letter.Job, text)
    id
  }
  let drain = fn(withdrawn) {
    // Readers still see the notice until we release the writer.
    let gate = writer_step.start(ledger)
    process.spawn(fn() {
      let assert Ok(True) = mail.withdraw(ledger, harness.id, withdrawn)
      Nil
    })
    assert writer_step.queued(gate, "-withdraw") == "queued"
    let answer = process.new_subject()
    process.send(
      harness.session,
      session.DrainSteering(run, answer, process.new_subject()),
    )
    assert writer_step.queued(gate, "-commit_drained_steering/") == "queued"
    assert writer_step.release(gate) == "released"
    let assert Ok(outcome) = process.receive(answer, 20_000)
    outcome
  }

  assert drain(post("already read")) == Ok(#(0, []))
  // Losing a notice must not turn a failed delivery of another row into
  // success. The next drain must still find that row, in order.
  let first = post("first")
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER fail_delivery BEFORE UPDATE OF delivered_at ON mail BEGIN SELECT RAISE(ABORT, 'injected delivery failure'); END",
      [],
    )
  let assert Error(reason) = drain(post("read before failed commit"))
  assert string.contains(reason, "injected delivery failure")
  assert mail.still_waiting(ledger, harness.id, [first]) == Ok([first])
  let assert Ok(_) =
    store_fixture.write(ledger, "DROP TRIGGER fail_delivery", [])

  let withdrawn = post("also read")
  let _ = post("last")
  let assert Ok(#(_, inputs)) = drain(withdrawn)
  assert inputs == [types.User("first"), types.User("last")]
  assert mail.queued(ledger, harness.id) == Ok([])
  process.send(release, Nil)
  h.idle(harness, 20_000)
  let users =
    list.filter_map(h.transcript(harness), fn(entry) {
      case entry.input {
        types.User(text) -> Ok(text)
        _ -> Error(Nil)
      }
    })
  assert users == ["start", "first", "last"]
  h.stop(harness)
}
