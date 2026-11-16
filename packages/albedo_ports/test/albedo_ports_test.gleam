//// A program missing from PATH is an error, not a crash, so a caller can
//// report or skip it.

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
