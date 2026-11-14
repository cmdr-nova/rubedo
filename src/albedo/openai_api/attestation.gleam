//// The streaming attestation marker that `albedo_openai_transport` splices
//// while it writes a body. The transport feeds every byte of the body before
//// and after the marker, with the placeholder in the marker's place, through
//// `update`, then writes `emit`'s value where the placeholder stood.
////
//// Invariants the transport checks or relies on: a body carries at most one
//// marker, no stored image follows it, and `emit` returns exactly as many
//// bytes as `placeholder`.

import gleam/dynamic.{type Dynamic}
import gleam/json.{type Json}

/// `{albedo_attest, Init, Update, Emit, Placeholder}` on the wire.
type Marker(state) {
  AlbedoAttest(
    init: fn() -> state,
    update: fn(state, Dynamic) -> state,
    emit: fn(state) -> BitArray,
    placeholder: BitArray,
  )
}

/// Raw JSON bytes `before`, the marker, then raw JSON bytes `after`. The
/// caller owns the JSON validity of the spliced text.
pub fn spliced(
  before before: String,
  init init: fn() -> state,
  update update: fn(state, BitArray) -> state,
  emit emit: fn(state) -> BitArray,
  placeholder placeholder: BitArray,
  after after: String,
) -> Json {
  let marker =
    AlbedoAttest(
      init,
      fn(state, data) { update(state, iolist_to_binary(data)) },
      emit,
      placeholder,
    )
  coerce([coerce(before), coerce(marker), coerce(after)])
}

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_binary(data: Dynamic) -> BitArray

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
