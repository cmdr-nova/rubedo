//// Mailbox coalescing and clock-dependent recovery cannot be ordered through
//// session E2E. These tests keep activity and turn-end boundaries deterministic.

import albedo/harness/extensions/mcp/watcher
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should

pub fn failed_probes_back_off_from_completion_and_activity_is_required_test() -> Nil {
  let initial = watcher.new(100, 0)
  watcher.should_probe(initial, True, 99) |> should.be_false
  watcher.should_probe(initial, False, 1000) |> should.be_false
  let failed = watcher.probed(initial, [], 150)
  watcher.should_probe(failed, True, 249) |> should.be_false
  watcher.should_probe(failed, True, 250) |> should.be_true
  let failed = watcher.probed(failed, [], 300)
  watcher.should_probe(failed, True, 499) |> should.be_false
  watcher.should_probe(failed, True, 500) |> should.be_true
}

pub fn repeated_failures_retain_the_capped_recovery_window_test() -> Nil {
  let _ =
    list.fold(
      [100, 200, 400, 800, 1600, 2000, 2000],
      watcher.new(100, 0),
      fn(state, wait) {
        let failed = watcher.probed(state, [], 10_000)
        watcher.should_probe(failed, True, 10_000 + wait - 1) |> should.be_false
        watcher.should_probe(failed, True, 10_000 + wait) |> should.be_true
        failed
      },
    )
  Nil
}

pub fn recovery_waits_for_turn_end_and_repeats_until_replaced_test() -> Nil {
  let pending = watcher.new(100, 0) |> watcher.probed(["a", "b"], 150)
  watcher.refresh_reason(pending, False) |> should.equal(None)
  watcher.should_probe(pending, True, 10_000) |> should.be_false
  watcher.refresh_reason(pending, True)
  |> should.equal(Some("MCP server a is reachable again"))
  let changed = watcher.changed(pending, "b")
  watcher.refresh_reason(changed, True)
  |> should.equal(watcher.refresh_reason(pending, True))
}

@external(erlang, "albedo_mcp_watcher_test_support", "mailbox_and_owner_death")
fn mailbox_and_owner_death() -> Bool

pub fn queued_turn_end_uses_first_callback_and_runtime_death_stops_watcher_test() -> Nil {
  mailbox_and_owner_death() |> should.be_true
}
