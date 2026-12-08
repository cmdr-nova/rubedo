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
