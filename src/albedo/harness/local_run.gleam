//// The host's runner for short local commands (`sdk/local_command`): it
//// finds the program on `PATH` and starts it in the command's directory
//// with the usage feed's environment allowlist, then collects its output
//// with the SDK's `collect`. Core callers run commands through `run`, and
//// the worktree service hands `run` to the worktree providers it calls.

import albedo/harness/sdk/local_command.{type Command, type Outcome}
import albedo_ports
import albedo_ports/subprocess

/// Run `command`. `Error(Nil)` when its program is not on `PATH`.
pub fn run(command: Command) -> Result(Outcome, Nil) {
  case albedo_ports.find_executable(command.program) {
    Error(Nil) -> Error(Nil)
    Ok(executable) -> {
      let merge = case command.merge_stderr {
        True -> [albedo_ports.StderrToStdout]
        False -> []
      }
      let settings = [
        albedo_ports.Args(command.args),
        albedo_ports.Cd(command.cwd),
        albedo_ports.ExitStatus,
        albedo_ports.Binary,
        albedo_ports.Hide,
        albedo_ports.Env(subprocess.command_environment()),
        ..merge
      ]
      case albedo_ports.start(executable, settings) {
        Error(reason) -> Ok(local_command.Failed(reason))
        Ok(port) ->
          Ok(local_command.collect(port, command.cap, command.timeout_ms))
      }
    }
  }
}
