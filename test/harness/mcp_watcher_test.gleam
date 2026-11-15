//// Mailbox coalescing and clock-dependent recovery cannot be ordered through
//// session E2E. These tests keep activity and turn-end boundaries deterministic.

import albedo/harness/extensions/mcp/owned
import albedo/harness/extensions/mcp/watcher
import albedo/harness/sdk/extension
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should
import harness/mcp_owner_support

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

/// Activity queued before adoption folds into one burst whose first
/// callback runs, and the runtime's death ends the watcher normally.
pub fn queued_turn_end_uses_first_callback_and_runtime_death_stops_watcher_test() -> Nil {
  let runtime = mcp_owner_support.start_runtime()
  let assert Ok(watching) =
    watcher.start(extension.preparation_owner(runtime.pid), [], 100)
  let refreshed = process.new_subject()
  let wrong = process.new_subject()
  let observer = watcher.observer(watching)
  // Queued while the watcher waits for adoption.
  watcher.report(watching, "a")
  watcher.observe(observer, False, fn(reason) {
    process.send(refreshed, reason)
  })
  watcher.observe(observer, True, fn(_) { process.send(wrong, Nil) })
  watcher.observe(observer, False, fn(_) { process.send(wrong, Nil) })
  let adopt = fn() { owned.adopt(watcher.handle(watching)) }
  mcp_owner_support.on_runtime(runtime, adopt) |> should.equal(Ok(Nil))
  process.receive(refreshed, 5000)
  |> should.equal(Ok("MCP server a changed what it offers"))
  // The same sender's next adoption is answered after the queued activity.
  mcp_owner_support.on_runtime(runtime, adopt) |> should.equal(Ok(Nil))
  process.receive(wrong, 0) |> should.equal(Error(Nil))
  let monitor = process.monitor(owned.pid(watcher.handle(watching)))
  mcp_owner_support.kill_wait(runtime.pid)
  mcp_owner_support.down(monitor) |> should.equal(process.Normal)
}
