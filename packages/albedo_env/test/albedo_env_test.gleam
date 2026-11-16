//// An unset variable and an empty one are different answers.

import albedo_env
import gleam/erlang/charlist.{type Charlist}
import gleam/option.{None, Some}
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn unset_and_empty_variables_differ_test() -> Nil {
  let name = "ALBEDO_ENV_TEST_VARIABLE"
  let _ = unsetenv(charlist.from_string(name))
  let assert None = albedo_env.lookup(name)
  assert albedo_env.get(name) == ""
  let _ = putenv(charlist.from_string(name), charlist.from_string(""))
  let assert Some("") = albedo_env.lookup(name)
  let _ = putenv(charlist.from_string(name), charlist.from_string("é"))
  let assert Some("é") = albedo_env.lookup(name)
  let _ = unsetenv(charlist.from_string(name))
  Nil
}

@external(erlang, "os", "putenv")
fn putenv(name: Charlist, value: Charlist) -> Bool

@external(erlang, "os", "unsetenv")
fn unsetenv(name: Charlist) -> Bool
