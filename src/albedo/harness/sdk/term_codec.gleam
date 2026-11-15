//// Erlang's external term format, for caches and fingerprints whose bytes
//// earlier daemons wrote or compare. Use JSON for new persisted data.

import albedo/harness/sdk/protect
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/result

type EncodeOption {
  Deterministic
  Compressed(level: Int)
}

type DecodeOption {
  Safe
}

/// `value` in the external term format.
@external(erlang, "erlang", "term_to_binary")
pub fn encode(value: a) -> BitArray

/// `value` in the external term format with map keys in a fixed order, so
/// equal values give equal bytes within one OTP release.
pub fn encode_deterministic(value: a) -> BitArray {
  term_to_binary(value, [Deterministic])
}

/// `value` in the external term format, compressed with zlib at `level`
/// from 0 to 9.
pub fn encode_compressed(value: a, level: Int) -> BitArray {
  term_to_binary(value, [Compressed(level)])
}

/// The term `bytes` encode. Bytes that are not an external term, or that
/// would create atoms or functions this node does not know, are an error.
pub fn decode_safe(bytes: BitArray) -> Result(Dynamic, Nil) {
  protect.attempt(fn() { binary_to_term(bytes, [Safe]) })
  |> result.replace_error(Nil)
}

/// The elements of a decoded tuple, in order, for shape checks that must
/// match the tuple's size exactly. Any other value is an error.
pub fn tuple(value: Dynamic) -> Result(List(Dynamic), Nil) {
  case is_tuple(value) {
    True -> Ok(tuple_to_list(value))
    False -> Error(Nil)
  }
}

/// A decoded record-shaped tuple: the name of its first element, which must
/// be an atom, and the remaining elements in order. Match the result on the
/// name and the exact element count.
pub fn tagged(value: Dynamic) -> Result(#(String, List(Dynamic)), Nil) {
  case tuple(value) {
    Ok([tag, ..rest]) ->
      case decode.run(tag, atom.decoder()) {
        Ok(tag) -> Ok(#(atom.to_string(tag), rest))
        Error(_) -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// A decoded binary. A bitstring whose size is not whole bytes is an error.
pub fn binary(value: Dynamic) -> Result(BitArray, Nil) {
  case is_binary(value) {
    True -> Ok(unsafe_binary(value))
    False -> Error(Nil)
  }
}

@external(erlang, "erlang", "is_binary")
fn is_binary(value: Dynamic) -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_binary(value: Dynamic) -> BitArray

@external(erlang, "erlang", "is_tuple")
fn is_tuple(value: Dynamic) -> Bool

@external(erlang, "erlang", "tuple_to_list")
fn tuple_to_list(value: Dynamic) -> List(Dynamic)

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(value: a, options: List(EncodeOption)) -> BitArray

@external(erlang, "erlang", "binary_to_term")
fn binary_to_term(bytes: BitArray, options: List(DecodeOption)) -> Dynamic
