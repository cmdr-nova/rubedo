//// The host's runner against a real process: output past the command's cap
//// ends the run `Truncated`, never `Exited`, so no caller takes the start
//// of an output for all of it.

import albedo/workspace/local_run
import albedo_sdk/local_command
import gleam/string

/// 300,000 zero bytes, collected under `cap`.
fn zeros(cap: Int) -> Result(local_command.Outcome, Nil) {
  local_run.run(local_command.Command(
    program: "head",
    args: ["-c", "300000", "/dev/zero"],
    cwd: "/",
    timeout_ms: 10_000,
    merge_stderr: False,
    cap: cap,
  ))
}

pub fn output_past_the_cap_is_truncated_test() -> Nil {
  let assert Ok(local_command.Truncated(0, start)) = zeros(65_536)
  assert string.code_unit_size(start) < 300_000
  let assert Ok(local_command.Exited(0, whole)) = zeros(300_000)
  assert string.code_unit_size(whole) == 300_000
}
