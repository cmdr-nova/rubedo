//// Erlang's external term format, for caches and fingerprints whose bytes
//// earlier daemons wrote or compare. Use JSON for new persisted data.

import albedo/harness/sdk/protect
import gleam/dynamic.{type Dynamic}
import gleam/result

type EncodeOption {
  Deterministic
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

/// The term `bytes` encode. Bytes that are not an external term, or that
/// would create atoms or functions this node does not know, are an error.
pub fn decode_safe(bytes: BitArray) -> Result(Dynamic, Nil) {
  protect.attempt(fn() { binary_to_term(bytes, [Safe]) })
  |> result.replace_error(Nil)
}

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(value: a, options: List(EncodeOption)) -> BitArray

@external(erlang, "erlang", "binary_to_term")
fn binary_to_term(bytes: BitArray, options: List(DecodeOption)) -> Dynamic
