//// Raw JSON with a digest part spliced into it, for a provider whose request
//// carries a digest of its own body, such as Claude Code's billing block.
//// `albedo_http/body` owns the digest part's rules and computes it while the
//// transport writes the body.

import albedo_http/body as request_body
import gleam/json.{type Json}

/// Raw JSON bytes `before`, the digest part, then raw JSON bytes `after`.
/// The caller owns the JSON validity of the spliced text.
pub fn spliced(
  before before: String,
  init init: fn() -> state,
  update update: fn(state, BitArray) -> state,
  emit emit: fn(state) -> BitArray,
  placeholder placeholder: BitArray,
  after after: String,
) -> Json {
  let digest = request_body.digest(init:, update:, emit:, placeholder:)
  coerce([coerce(before), digest, coerce(after)])
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
