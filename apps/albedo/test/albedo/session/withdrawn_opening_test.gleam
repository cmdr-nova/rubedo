//// A turn whose opening commit loses a row to a withdrawal starts again with
//// what still waits.
////
//// Defect: the session takes its waiting rows, then queues the commit that
//// marks them delivered. A row withdrawn between the two (the kernel takes a
//// job notice back once the model read the job's result) failed the whole
//// commit, and the session reported "waiting inputs are blocked: mail ... was
//// already delivered" and started nothing for 15 s.

import albedo/runtime
import albedo/session/session_fixture
import albedo/storage/mail
import albedo/support/store_fixture
import albedo/support/turn_harness as h
import albedo/support/writer_step
import albedo_sdk/letter as mail_value
import gleam/erlang/process
import gleam/list
import gleam/option.{None}
import gleam/string
import sqlight

pub fn a_row_withdrawn_before_the_opening_commit_does_not_block_test() -> Nil {
  let harness = h.start([h.text("read it")], [])
  let ledger = runtime.ledger(harness.host)
  // The row waits for the session without the session hearing of it: it is
  // posted to another session and moved over.
  session_fixture.create(harness.host, "elsewhere", harness.workspace)
  let withdrawn = mail.new_id()
  let assert Ok(_) =
    mail.post(
      ledger,
      withdrawn,
      "elsewhere",
      None,
      "outside",
      mail_value.Message,
      "the withdrawn letter",
    )
  let assert Ok(_) =
    store_fixture.write(ledger, "UPDATE mail SET recipient = ? WHERE id = ?", [
      sqlight.text(harness.id),
      sqlight.text(withdrawn),
    ])
  // The withdrawal and a second letter queue behind the held writer, then
  // the session takes the first row and queues its commit behind both.
  let gate = writer_step.start(ledger)
  process.spawn(fn() {
    let assert Ok(True) = mail.withdraw(ledger, harness.id, withdrawn)
    let assert Ok(_) =
      mail.post(
        ledger,
        mail.new_id(),
        harness.id,
        None,
        "outside",
        mail_value.Message,
        "the letter that still waits",
      )
    Nil
  })
  assert writer_step.queued(gate, "-withdraw") == "queued"
  mail.tell(harness.id)
  assert writer_step.queued(gate, "-prepare_turn_pipeline/") == "queued"
  assert writer_step.release(gate) == "released"
  settle(harness, 5000)
  assert h.session_summary(harness).status.blocking_reason == None
  let kept = list.map(h.transcript(harness), h.describe)
  let read = fn(text) { list.count(kept, string.contains(_, text)) }
  assert read("the withdrawn letter") == 0
  assert read("the letter that still waits") == 1
  h.stop(harness)
}

/// Idle with nothing unread, or a panic once `remaining` ms have passed.
fn settle(harness: h.Harness, remaining: Int) -> Nil {
  h.idle(harness, 20_000)
  let assert Ok(waiting) = mail.queued(runtime.ledger(harness.host), harness.id)
  case waiting, remaining > 0 {
    [], _ -> Nil
    _, True -> {
      // A wake already sent may still be on its way to the actor.
      process.sleep(50)
      settle(harness, remaining - 50)
    }
    _, False -> panic as "the session rests with unread mail"
  }
}
