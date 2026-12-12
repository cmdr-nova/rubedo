//// A callback's name must not print its closure's environment, which may
//// hold a secret.

import albedo_process
import albedo_process/internal/term
import gleam/bit_array
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/result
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

/// A sealed build decodes its extensions' closures before their modules load,
/// and `erlang:fun_info` has no name for such a closure until then.
pub fn a_callback_whose_module_is_not_loaded_is_named_by_its_arity_test() -> Nil {
  let encoded = term_to_binary(fn(value: Int) { value })
  // The test module's name, swapped for one of the same length.
  let assert Ok(#(before, after)) =
    split_once(encoded, <<"albedo_process_test">>, 0)
  let callback: fn(Int) -> Int =
    binary_to_term(bit_array.concat([before, <<"albedo_process_gone">>, after]))
  assert albedo_process.callback_name(callback) == "albedo_process_gone:fun/1"
}

/// `bytes` split around the first `needle` at or after `offset`.
fn split_once(
  bytes: BitArray,
  needle: BitArray,
  offset: Int,
) -> Result(#(BitArray, BitArray), Nil) {
  let size = bit_array.byte_size(needle)
  let total = bit_array.byte_size(bytes)
  use candidate <- result.try(bit_array.slice(bytes, offset, size))
  case candidate == needle {
    True -> {
      let assert Ok(before) = bit_array.slice(bytes, 0, offset)
      let assert Ok(after) =
        bit_array.slice(bytes, offset + size, total - offset - size)
      Ok(#(before, after))
    }
    False -> split_once(bytes, needle, offset + 1)
  }
}

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(term: term) -> BitArray

@external(erlang, "erlang", "binary_to_term")
fn binary_to_term(bytes: BitArray) -> term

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
