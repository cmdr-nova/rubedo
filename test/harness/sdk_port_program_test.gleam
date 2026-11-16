//// A program missing from PATH is an error, not a crash: the maintenance
//// sweep and transfers rely on that to report or skip it.

import albedo/harness/sdk/port_program

pub fn a_missing_program_is_an_error_test() -> Nil {
  let assert Error(Nil) =
    port_program.find_executable("albedo-no-such-program-on-path")
  Nil
}

pub fn a_present_program_has_its_path_test() -> Nil {
  let assert Ok(path) = port_program.find_executable("sh")
  let assert True = path != ""
  Nil
}
