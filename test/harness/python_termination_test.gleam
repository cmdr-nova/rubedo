//// Incomplete native verdicts must retain cleanup ownership. E2E cannot make
//// the signal helper return a partial response or duplicate a target identity.

import albedo/harness/kernel/termination
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json

pub fn missing_group_confirmation_retains_cleanup_test() -> Nil {
  let assert termination.UnconfirmedCleanup(_) =
    termination.assess(["kernel", "job late"], [#("kernel", True, "")])
  let assert termination.UnconfirmedCleanup(_) =
    termination.assess(["kernel"], [])
  Nil
}

pub fn duplicate_confirmation_is_not_an_acknowledgment_test() -> Nil {
  let assert termination.UnconfirmedCleanup(_) =
    termination.assess(["kernel"], [
      #("kernel", True, ""),
      #("kernel", True, ""),
    ])
  Nil
}

pub fn repeated_stop_requires_fresh_complete_confirmation_test() -> Nil {
  let targets = ["kernel", "job late"]
  let assert termination.UnconfirmedCleanup("job survived KILL") =
    termination.assess(targets, [
      #("kernel", True, ""),
      #("job late", False, "job survived KILL"),
    ])
  let assert termination.ConfirmedTermination =
    termination.assess(targets, [
      #("kernel", True, ""),
      #("job late", True, ""),
    ])
  Nil
}

@external(erlang, "albedo_python_shutdown_support", "late_job_and_failed_forget")
fn late_job_and_failed_forget() -> Bool

pub fn late_job_is_owned_across_failed_cleanup_and_repeated_stop_test() -> Nil {
  assert late_job_and_failed_forget()
}

@external(erlang, "albedo_python_cleanup_test_support", "cleanup_failures")
fn cleanup_failures() -> Bool

pub fn incomplete_native_cleanup_retains_jobs_and_spare_retry_authority_test() -> Nil {
  assert cleanup_failures()
}

fn verdict(text: String) -> dynamic.Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

pub fn a_surviving_group_is_described_and_a_malformed_verdict_confirms_nothing_test() -> Nil {
  let assert termination.UnconfirmedCleanup(
    "kernel: process group 12 survived TERM+KILL (a; b) (zombie)",
  ) =
    termination.judge(["kernel"], [
      verdict(
        "{\"label\":\"kernel\",\"gone\":false,\"pgid\":12,\"signals\":[\"TERM\",\"KILL\"],\"failures\":[\"a\",\"b\"],\"note\":\"zombie\"}",
      ),
    ])
  let assert termination.UnconfirmedCleanup(
    "termination helper returned an invalid target verdict",
  ) = termination.judge([], [verdict("{\"label\":\"kernel\",\"gone\":\"no\"}")])
  let assert Error("boom") =
    termination.answer(verdict("{\"ok\":false,\"error\":\"boom\"}"))
  Nil
}
