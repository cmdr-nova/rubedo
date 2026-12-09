//// A callback's name must not print its closure's environment, which may
//// hold a secret.

import albedo_process
import albedo_process/internal/term
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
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

pub fn decode_pid_accepts_pids_and_rejects_other_terms_test() -> Nil {
  let self = process.self()
  assert albedo_process.decode_pid(term.to_dynamic(self)) == Ok(self)
  assert albedo_process.decode_pid(atom.to_dynamic(atom.create("undefined")))
    == Error(Nil)
  assert albedo_process.decode_pid(dynamic.int(42)) == Error(Nil)
  assert decode.run(term.to_dynamic(self), albedo_process.pid_decoder())
    == Ok(self)
  let assert Error(_) =
    decode.run(dynamic.string("not a pid"), albedo_process.pid_decoder())
  Nil
}

pub fn unique_integer_helpers_preserve_uniqueness_sign_and_order_test() -> Nil {
  let first = albedo_process.unique_integer()
  let second = albedo_process.unique_integer()
  assert first != second

  let pos_first = albedo_process.unique_positive_integer()
  let pos_second = albedo_process.unique_positive_integer()
  assert pos_first > 0
  assert pos_second > 0
  assert pos_first != pos_second

  let mono_first = albedo_process.unique_monotonic_positive_integer()
  let mono_second = albedo_process.unique_monotonic_positive_integer()
  let mono_third = albedo_process.unique_monotonic_positive_integer()
  assert mono_first > 0
  assert mono_second > mono_first
  assert mono_third > mono_second
}
