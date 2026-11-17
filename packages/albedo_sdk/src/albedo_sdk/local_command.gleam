//// Short local commands such as git, jj and `ssh -G`: what a caller asks to
//// run, how the run ended, and how a run's output is collected. Running one
//// is the host's: its runner (`albedo/workspace/local_run`) finds the program
//// on `PATH`, starts it with the usage feed's environment allowlist in the
//// directory it is about, and collects its output with `collect`. Code that
//// runs commands receives the host's `Runner`. Callers decide what each
//// outcome means.

import albedo_clock
import albedo_ports
import gleam/bit_array
import gleam/erlang/port.{type Port}
import gleam/list

/// A command to run: `program` from `PATH` with `args`, in `cwd`, killed at
/// `timeout_ms`. With `merge_stderr` its stderr joins the output. Output
/// past `cap` bytes is discarded; the chunk that crosses it is kept.
pub type Command {
  Command(
    program: String,
    args: List(String),
    cwd: String,
    timeout_ms: Int,
    merge_stderr: Bool,
    cap: Int,
  )
}

/// How a command that was found on `PATH` ended.
pub type Outcome {
  /// It exited with `status`, having written `output` (possibly capped).
  Exited(status: Int, output: String)
  /// It was still running at the deadline and was killed.
  TimedOut
  /// The port could not open; `reason` is the Erlang error, printed.
  Failed(reason: String)
}

/// Runs a command, or answers `Error(Nil)` when its program is not on
/// `PATH`. The host supplies it.
pub type Runner =
  fn(Command) -> Result(Outcome, Nil)

/// The outcome of the command `port` runs, opened with `exit_status` and
/// `binary`: its output up to `cap` bytes once it exits, or `TimedOut` after
/// killing it when it is still running `timeout_ms` from now.
pub fn collect(port: Port, cap: Int, timeout_ms: Int) -> Outcome {
  drain(port, [], 0, cap, albedo_clock.monotonic_ms() + timeout_ms)
}

fn drain(
  port: Port,
  kept: List(BitArray),
  size: Int,
  cap: Int,
  deadline: Int,
) -> Outcome {
  case albedo_ports.next(port, albedo_ports.remaining(deadline)) {
    Ok(albedo_ports.Data(_)) if size >= cap ->
      drain(port, kept, size, cap, deadline)
    Ok(albedo_ports.Data(data)) ->
      drain(
        port,
        [data, ..kept],
        size + bit_array.byte_size(data),
        cap,
        deadline,
      )
    Ok(albedo_ports.Exited(status)) ->
      Exited(status, unchecked_text(bit_array.concat(list.reverse(kept))))
    Ok(_) -> drain(port, kept, size, cap, deadline)
    Error(Nil) -> {
      albedo_ports.kill(port)
      TimedOut
    }
  }
}

/// The command's output as the caller's text. It is not checked: callers
/// have always read the bytes the command wrote.
@external(erlang, "gleam_stdlib", "identity")
fn unchecked_text(bytes: BitArray) -> String
