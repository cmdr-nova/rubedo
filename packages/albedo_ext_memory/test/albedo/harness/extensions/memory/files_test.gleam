//// Import receipts and transfer digests are bytes earlier daemons wrote, so
//// the Gleam codec must produce and accept exactly the native term format.
//// The golden values came from the former Erlang codec.

import albedo/harness/extensions/memory/files
import gleam/bit_array

pub fn receipts_keep_their_stored_bytes_test() -> Nil {
  assert bit_array.base16_encode(
      files.encode_receipt(files.Done([#(<<"k">>, <<"d">>)])),
    )
    == "836802610168027704646F6E656C0000000168026D000000016B6D00000001646A"
  assert bit_array.base16_encode(
      files.encode_receipt(files.Pending([], <<"b">>, <<"a">>)),
    )
    == "83680261016804770770656E64696E676A6D00000001626D0000000161"
  assert bit_array.base16_encode(files.term_digest(#("origin", "transfer")))
    == "CF415F5B255D856BBCB7A67B161444A3FE3723D704567C8F918B9CEC2A9A60F7"
}

pub fn stored_receipts_decode_to_their_state_test() -> Nil {
  let assert Ok(done) =
    bit_array.base16_decode(
      "836802610168027704646F6E656C0000000168026D000000016B6D00000001646A",
    )
  assert files.decode_receipt(done) == Ok(files.Done([#(<<"k">>, <<"d">>)]))
  let assert Ok(pending) =
    bit_array.base16_decode(
      "83680261016804770770656E64696E676A6D00000001626D0000000161",
    )
  assert files.decode_receipt(pending)
    == Ok(files.Pending([], <<"b">>, <<"a">>))
}

pub fn malformed_receipts_are_refused_test() -> Nil {
  assert files.decode_receipt(<<"garbage">>)
    == Error("invalid memory import receipt")
  // {2, {done, []}}: an unknown version.
  let assert Ok(version) =
    bit_array.base16_decode("836802610268027704646F6E656A")
  assert files.decode_receipt(version) == Error("invalid memory import receipt")
  // {1, {done, [x]}}: a source that is not a pair of binaries.
  let assert Ok(source) =
    bit_array.base16_decode("836802610168027704646F6E656C000000017701786A")
  assert files.decode_receipt(source) == Error("invalid memory import sources")
}
