//// An unset variable and an empty one are different answers, and `set` and
//// `unset` change what a lookup reads.

import albedo_env
import albedo_env/log
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn unset_and_empty_variables_differ_test() -> Nil {
  let name = "ALBEDO_ENV_TEST_VARIABLE"
  albedo_env.unset(name)
  let assert None = albedo_env.lookup(name)
  assert albedo_env.get(name) == ""
  albedo_env.set(name, "")
  let assert Some("") = albedo_env.lookup(name)
  albedo_env.set(name, "é")
  let assert Some("é") = albedo_env.lookup(name)
  assert list.contains(albedo_env.all(), #(name, "é"))
  albedo_env.unset(name)
  let assert None = albedo_env.lookup(name)
  assert !list.any(albedo_env.all(), fn(entry) { entry.0 == name })
  Nil
}

pub fn error_with_group_leader_logs_without_raising_test() -> Nil {
  // Verify OTP logger:error/3 accepts the Gleam Dict(Atom, Pid) metadata map.
  log.error_with_group_leader("albedo_env test log", process.self())
  Nil
}

pub fn os_pid_returns_a_positive_integer_string_test() -> Nil {
  let pid_text = albedo_env.os_pid()
  let assert Ok(pid) = int.parse(pid_text)
  assert pid > 0
  assert int.to_string(pid) == pid_text
  Nil
}

pub fn os_type_returns_a_named_family_test() -> Nil {
  let name = case albedo_env.os_type() {
    albedo_env.Unix(name) | albedo_env.Win32(name) -> name
  }
  assert name != ""
  Nil
}
