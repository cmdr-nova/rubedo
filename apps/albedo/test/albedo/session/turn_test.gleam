/// Late and cancelled run ownership cannot be reliably scheduled in E2E.
import albedo/session/session_activity
import albedo/session/turn
import albedo_sdk/compaction
import albedo_sdk/session_info
import gleam/erlang/process
import gleam/option.{None, Some}
import gleeunit/should

fn run(id: String, work: turn.Work) -> turn.Run {
  let pid = process.spawn(fn() { Nil })
  turn.new_run(id, pid, process.monitor(pid), turn.latch(), work)
}

fn running(id: String) -> turn.Activity {
  turn.Running(run(id, turn.Turn(None)))
}

pub fn late_messages_from_an_old_run_are_not_owned_test() -> Nil {
  let activity = running("current")
  turn.owner(activity, "old") |> should.equal(None)
  turn.live(activity, "old") |> should.be_false
  turn.live(activity, "current") |> should.be_true
  turn.owner(turn.Resting, "current") |> should.equal(None)
}

// A cancelled run may still save completed tool results but may not publish
// or take queued input.
pub fn cancelled_run_still_owns_writes_but_is_not_live_test() -> Nil {
  let activity = turn.cancel(running("a"), [])
  turn.live(activity, "a") |> should.be_false
  let assert Some(owned) = turn.owner(activity, "a")
  owned.cancelled |> should.be_true
  turn.cancel(turn.Resting, []) |> should.equal(turn.Resting)
}

// A turn shows compacting while its worker compacts ahead of a request, and
// returns to its stage when the request's context is recorded.
pub fn a_turn_shows_compacting_until_its_request_is_prepared_test() -> Nil {
  let phase = fn(activity) {
    session_activity.status(activity, False, None).phase
  }
  let activity = turn.committed(running("a"), "a", session_info.Tool)
  phase(activity) |> should.equal(session_activity.Running)
  let compacting =
    turn.progress(activity, "a", compaction.CompactionStarted("coding-lcm"), 1)
  phase(compacting) |> should.equal(session_activity.Compacting)
  turn.clear_compaction(compacting, "old") |> should.equal(compacting)
  turn.progress(compacting, "old", compaction.StepCompleted, 2)
  |> should.equal(compacting)
  let cancelled = turn.cancel(compacting, [])
  turn.progress(cancelled, "a", compaction.StepCompleted, 2)
  |> should.equal(cancelled)
  let with_calls =
    turn.progress(compacting, "a", compaction.CallStarted, 2)
    |> turn.progress("a", compaction.CallStarted, 2)
    |> turn.progress("a", compaction.CallFinished, 3)
  let assert Some(progress) =
    session_activity.status(with_calls, False, None).compaction
  progress.active |> should.equal(1)
  let cleared_calls =
    turn.progress(with_calls, "a", compaction.CallFinished, 4)
    |> turn.progress("a", compaction.CallFinished, 5)
  let assert Some(progress) =
    session_activity.status(cleared_calls, False, None).compaction
  progress.active |> should.equal(0)
  phase(turn.clear_compaction(compacting, "a"))
  |> should.equal(session_activity.Running)
  phase(turn.committed(compacting, "a", session_info.Model))
  |> should.equal(session_activity.Generating)
}

pub fn unquiet_clears_only_the_quiet_slot_test() -> Nil {
  turn.quiet(turn.Resting) |> should.be_false
  let active = running("a")
  let assert turn.Running(run) = active
  turn.quieted(run.stop) |> should.be_false
  turn.quiet(active) |> should.be_true
  turn.quieted(run.stop) |> should.be_true
  turn.raised(run.stop) |> should.be_false
  turn.unquiet(run.stop)
  turn.quieted(run.stop) |> should.be_false
  turn.raised(run.stop) |> should.be_false
}

pub fn repeated_interrupt_preserves_the_tools_cut_off_by_the_first_test() -> Nil {
  let activity = turn.cancel(running("a"), ["python"])
  // The session clears live tool progress after the first interrupt.
  let retried = turn.cancel(activity, [])
  let assert Some(owned) = turn.owner(retried, "a")
  owned.cut_off |> should.equal(["python"])
}
