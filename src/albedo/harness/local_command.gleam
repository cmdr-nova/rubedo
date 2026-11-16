//// Short local commands such as git, jj and `ssh -G`, run with the usage
//// feed's environment allowlist, a deadline, and a stdout cap, in the
//// directory they are about. Callers decide what each outcome means.

import albedo/harness/sdk/port_program
import albedo/harness/sdk/subprocess
import albedo_clock
import gleam/bit_array
import gleam/erlang/port.{type Port}
import gleam/list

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
/// `cap` bytes is discarded; the chunk that crosses it is kept.
pub fn run(
  program: String,
  args: List(String),
  cwd: String,
  timeout_ms: Int,
  merge_stderr merge_stderr: Bool,
  cap cap: Int,
) -> Result(Outcome, Nil) {
  case port_program.find_executable(program) {
    Error(Nil) -> Error(Nil)
    Ok(executable) -> {
      let merge = case merge_stderr {
        True -> [port_program.StderrToStdout]
        False -> []
      }
      let settings = [
        port_program.Args(args),
        port_program.Cd(cwd),
        port_program.ExitStatus,
        port_program.Binary,
        port_program.Hide,
        port_program.Env(subprocess.command_environment()),
        ..merge
      ]
      case port_program.start(executable, settings) {
        Error(reason) -> Ok(Failed(reason))
        Ok(port) ->
          Ok(drain(port, [], 0, cap, albedo_clock.monotonic_ms() + timeout_ms))
      }
    }
  }
}

fn drain(
  port: Port,
  kept: List(BitArray),
  size: Int,
  cap: Int,
  deadline: Int,
) -> Outcome {
  case port_program.next(port, port_program.remaining(deadline)) {
    Ok(port_program.Data(_)) if size >= cap ->
      drain(port, kept, size, cap, deadline)
    Ok(port_program.Data(data)) ->
      drain(
        port,
        [data, ..kept],
        size + bit_array.byte_size(data),
        cap,
        deadline,
      )
    Ok(port_program.Exited(status)) ->
      Exited(status, unchecked_text(bit_array.concat(list.reverse(kept))))
    Ok(_) -> drain(port, kept, size, cap, deadline)
    Error(Nil) -> {
      port_program.kill(port)
      TimedOut
    }
  }
}

/// The command's output as the caller's text. It is not checked: callers
/// have always read the bytes the command wrote.
@external(erlang, "gleam_stdlib", "identity")
fn unchecked_text(bytes: BitArray) -> String
