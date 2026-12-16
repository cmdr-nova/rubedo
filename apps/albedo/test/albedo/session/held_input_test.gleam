//// A person's waiting message held while they edit it (`session.hold_input`)
//// stays held when the session actor is replaced, as after a daemon crash:
//// the new actor reads the hold from the store, starts nothing until it is
//// released, and lets it lapse by itself when no client renews it.
////
//// Defects: a restarted actor that forgets the hold and sends the message
//// half edited; one that keeps it held forever because no client is left to
//// release it. The queue's order is checked in queue_test; these run the
//// real session actor and store on the in-process harness, with the hold's
//// stored expiry moved close instead of waiting out `session.hold_ms`.

import albedo/runtime
import albedo/session
import albedo/support/store_fixture
import albedo/support/turn_harness as h
import albedo_clock
import gleam/erlang/process
import gleam/list
import gleam/string
import sqlight

const held_text = "held-message-zq"

pub fn a_hold_outlives_the_actor_until_it_is_released_test() -> Nil {
  let #(harness, held) = held_behind_a_running_turn()
  let harness = h.restart(harness)
  h.idle(harness, 30_000)
  // A turn the restarted actor started would be under way by now.
  // nolint: albedo_test_sleep -- Settle window verifying restarted actor does not start a held turn.
  process.sleep(500)
  h.idle(harness, 30_000)
  assert !sent(harness)
  let assert Ok(_) = session.release_input(harness.session, held)
  h.idle(harness, 30_000)
  wait_until_sent(harness, 100)
  h.stop(harness)
}

pub fn a_restored_hold_lapses_without_a_client_test() -> Nil {
  let #(harness, held) = held_behind_a_running_turn()
  session.close(harness.session)
  let assert Ok(_) =
    store_fixture.write(
      runtime.ledger(harness.host),
      "UPDATE mail SET held_until=? WHERE id=?",
      [sqlight.int(albedo_clock.system_ms() + 300), sqlight.text(held)],
    )
  let harness = h.reopen(harness)
  wait_until_sent(harness, 100)
  h.stop(harness)
}

/// A session whose first turn waits on the provider, with a second message
/// queued behind it and held.
fn held_behind_a_running_turn() -> #(h.Harness, String) {
  let reached = process.new_subject()
  let harness =
    h.start(
      [
        h.Reply([], h.Waits(reached, h.text_turn("first answer"))),
        // Spare answers for whatever runs after the restart.
        h.text("second answer"),
        h.text("third answer"),
      ],
      [],
    )
  let _ = h.say(harness, "first message")
  let assert Ok(_release) = process.receive(reached, 20_000)
  let held = h.say(harness, held_text)
  let assert Ok(Nil) = session.hold_input(harness.session, held)
  #(harness, held)
}

fn sent(harness: h.Harness) -> Bool {
  list.any(h.requests(harness), fn(request) {
    string.contains(string.inspect(request.input), held_text)
  })
}

/// Waits up to `tries` tenths of a second for the held message to reach the
/// provider.
fn wait_until_sent(harness: h.Harness, tries: Int) -> Nil {
  case sent(harness), tries {
    True, _ -> Nil
    False, 0 -> panic as "the held message never reached the provider"
    False, _ -> {
      // nolint: albedo_test_sleep -- Polling interval waiting for released message to reach provider.
      process.sleep(100)
      wait_until_sent(harness, tries - 1)
    }
  }
}
