//// Short local commands such as git, jj and `ssh -G`, run with the usage
//// feed's environment allowlist, a deadline, and a stdout cap, in the
//// directory they are about. The port itself lives in
//// `albedo_local_command.erl`; callers decide what each outcome means.

import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}

/// How a command that was found on `PATH` ended.
pub type Outcome {
  /// It exited with `status`, having written `output` (possibly capped).
  Exited(status: Int, output: String)
  /// It was still running at the deadline and was killed.
  TimedOut
  /// The port could not open; `reason` is the Erlang error, printed.
  Failed(reason: String)
}

/// Run `program` from `PATH` in `cwd`. `Error(Nil)` when it is not on
/// `PATH`. With `merge_stderr` its stderr joins the output. Output past
/// `cap` bytes is discarded.
pub fn run(
  program: String,
  args: List(String),
  cwd: String,
  timeout_ms: Int,
  merge_stderr merge_stderr: Bool,
  cap cap: Int,
) -> Result(Outcome, Nil) {
  let executable = find_executable(charlist.from_string(program))
  case executable == atom.to_dynamic(atom.create("false")) {
    True -> Error(Nil)
    False ->
      Ok(native_run(executable, args, cwd, timeout_ms, merge_stderr, cap))
  }
}

@external(erlang, "os", "find_executable")
fn find_executable(name: Charlist) -> Dynamic

@external(erlang, "albedo_local_command", "run")
fn native_run(
  executable: Dynamic,
  args: List(String),
  cwd: String,
  timeout_ms: Int,
  merge_stderr: Bool,
  cap: Int,
) -> Outcome
