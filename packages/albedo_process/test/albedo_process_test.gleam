//// A callback's name must not print its closure's environment, which may
//// hold a secret.

import albedo_process
import gleam/string
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn a_callback_name_leaves_out_its_environment_test() -> Nil {
  let secret = "sk-not-for-logs"
  let name = albedo_process.callback_name(fn() { secret })
  let assert "albedo_process_test:" <> _ = name
  let assert False = string.contains(name, secret)
  Nil
}
