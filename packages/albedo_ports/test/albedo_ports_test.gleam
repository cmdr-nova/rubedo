//// A program missing from PATH is an error, not a crash, so a caller can
//// report or skip it, and a program that ends is described by how it ended.

import albedo_ports
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn a_missing_program_is_an_error_test() -> Nil {
  let assert Error(Nil) =
    albedo_ports.find_executable("albedo-no-such-program-on-path")
  Nil
}

pub fn a_present_program_has_its_path_test() -> Nil {
  let assert Ok(path) = albedo_ports.find_executable("sh")
  let assert True = path != ""
  Nil
}

/// The VM reports a program a signal ended as 128 + the signal's number, so a
/// relay killed by someone else reads as that, not as a status it chose.
pub fn a_program_a_signal_ends_is_described_by_its_signal_test() -> Nil {
  let port =
    albedo_ports.open("/bin/sh", [
      albedo_ports.Args(["-c", "kill -TERM $$"]),
      albedo_ports.ExitStatus,
      albedo_ports.Binary,
    ])
  let status = albedo_ports.exit_status(port)
  assert albedo_ports.describe_exit(status)
    == "was stopped by SIGTERM (status 143)"
  assert albedo_ports.describe_exit(2) == "exited with status 2"
}
