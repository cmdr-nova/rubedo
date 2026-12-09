//// Mailbox coalescing and clock-dependent recovery cannot be ordered through
//// session E2E. These tests keep activity and turn-end boundaries deterministic.
//// The property replays generated histories of activity, probe outcomes and
//// catalogue changes against the documented policy (extensions/mcp/README.md):
//// probe only on activity with a server offline and no refresh pending,
//// back off from each failed probe's completion, doubling to twenty times
//// the retry, ask for a refresh only at a turn's end, and keep every reason
//// until the watcher is replaced.

import albedo/composition/mcp_owner_support
import albedo_ext_mcp/watcher
import albedo_property
import albedo_sdk/extension
import albedo_sdk/worker
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should
import qcheck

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
    watcher.start(extension.preparation_owner(runtime.pid), [], 100, None)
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
  let adopt = fn() { worker.adopt_handle(watcher.handle(watching)) }
  mcp_owner_support.on_runtime(runtime, adopt) |> should.equal(Ok(Nil))
  process.receive(refreshed, 5000)
  |> should.equal(Ok("MCP server a changed what it offers"))
  // The same sender's next adoption is answered after the queued activity.
  mcp_owner_support.on_runtime(runtime, adopt) |> should.equal(Ok(Nil))
  process.receive(wrong, 0) |> should.equal(Error(Nil))
  let monitor = process.monitor(worker.pid(watcher.handle(watching)))
  mcp_owner_support.kill_wait(runtime.pid)
  mcp_owner_support.down(monitor) |> should.equal(process.Normal)
}

type Op {
  /// Session activity `after` ms later, with or without a server offline,
  /// at a turn's end or not. A probe it starts finds `back` reachable and
  /// takes `took` ms.
  Activity(
    after: Int,
    offline: Bool,
    turn_ended: Bool,
    back: List(String),
    took: Int,
  )
  /// Activity `delta` ms from when the next probe is due, so the deadline
  /// itself is tried.
  Due(delta: Int, back: List(String), took: Int)
  /// A connector found server `name`'s catalogue changed.
  Changed(name: String)
}

fn op() -> qcheck.Generator(Op) {
  let names = qcheck.from_generators(qcheck.return("a"), [qcheck.return("b")])
  qcheck.from_weighted_generators(
    #(6, {
      use after <- qcheck.bind(qcheck.bounded_int(0, 3000))
      use offline <- qcheck.bind(
        qcheck.from_weighted_generators(#(4, qcheck.return(True)), [
          #(1, qcheck.return(False)),
        ]),
      )
      use turn_ended <- qcheck.bind(qcheck.bool())
      use back <- qcheck.bind(
        qcheck.from_weighted_generators(#(5, qcheck.return([])), [
          #(1, qcheck.map(names, fn(name) { [name] })),
        ]),
      )
      use took <- qcheck.map(qcheck.bounded_int(0, 400))
      Activity(after, offline, turn_ended, back, took)
    }),
    [
      #(1, qcheck.map(names, Changed)),
      #(3, {
        use delta <- qcheck.bind(qcheck.bounded_int(-1, 0))
        use took <- qcheck.map(qcheck.bounded_int(0, 400))
        Due(delta, [], took)
      }),
    ],
  )
}

/// What the documented policy expects between events.
type Expected {
  Expected(now: Int, reasons: List(String), failures: Int, due: Int)
}

pub fn the_watcher_follows_its_documented_policy_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use ops <- albedo_property.run(
    400,
    qcheck.generic_list(op(), qcheck.bounded_int(0, 40)),
  )
  let retry = 100
  let start = #(watcher.new(retry, 0), Expected(0, [], 0, retry))
  let _ =
    list.fold(ops, start, fn(pair, op) {
      let #(state, expected) = pair
      let op = case op {
        Due(delta, back, took) ->
          Activity(
            int.max(0, expected.due + delta - expected.now),
            True,
            True,
            back,
            took,
          )
        other -> other
      }
      case op {
        Changed(name) -> #(
          watcher.changed(state, name),
          Expected(
            ..expected,
            reasons: list.append(expected.reasons, [
              "MCP server " <> name <> " changed what it offers",
            ]),
          ),
        )
        Due(..) -> pair
        Activity(after, offline, _turn_ended, back, took) -> {
          let now = expected.now + after
          let due = expected.reasons == [] && offline && now >= expected.due
          assert watcher.should_probe(state, offline, now) == due
          let #(state, expected) = case due {
            False -> #(state, Expected(..expected, now:))
            True -> {
              let done = now + took
              let state = watcher.probed(state, back, done)
              case back {
                [] -> {
                  let wait =
                    int.min(retry * pow2(expected.failures), retry * 20)
                  #(
                    state,
                    Expected(done, [], expected.failures + 1, done + wait),
                  )
                }
                names -> #(
                  state,
                  Expected(
                    done,
                    list.map(names, fn(name) {
                      "MCP server " <> name <> " is reachable again"
                    }),
                    0,
                    done,
                  ),
                )
              }
            }
          }
          // A refresh is asked for only at a turn's end, and names the
          // oldest pending reason.
          assert watcher.refresh_reason(state, False) == None
          assert watcher.refresh_reason(state, True)
            == case expected.reasons {
              [first, ..] -> Some(first)
              [] -> None
            }
          #(state, expected)
        }
      }
    })
  Nil
}

fn pow2(n: Int) -> Int {
  case n {
    0 -> 1
    _ -> 2 * pow2(n - 1)
  }
}
