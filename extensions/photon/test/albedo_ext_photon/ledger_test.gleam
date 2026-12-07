//// Photon ledger body bounding across UTF-8 multibyte scalar boundaries.

import albedo_bytes
import albedo_ext_photon/ledger
import albedo_property
import albedo_sdk/input
import gleam/bit_array
import gleam/int
import gleam/string
import qcheck

const truncation_suffix = "\n[iMessage text truncated]"

pub fn bounded_body_truncates_on_scalar_boundaries_property_test() -> Nil {
  let pad_gen =
    qcheck.from_generators(qcheck.return("a"), [
      qcheck.return("é"),
      qcheck.return("€"),
      qcheck.return("😀"),
    ])
  let scalar_gen =
    qcheck.from_weighted_generators(#(2, qcheck.return("a")), [
      #(2, qcheck.return("é")),
      #(2, qcheck.return("€")),
      #(2, qcheck.return("😀")),
    ])
  let tail_gen =
    albedo_property.sequence([#(1, scalar_gen)], 0, 20)
    |> qcheck.map(string.concat)
  let budget = input.max_body_bytes - string.code_unit_size(truncation_suffix)

  let case_gen =
    qcheck.map4(
      qcheck.bool(),
      pad_gen,
      qcheck.bounded_int(0, 32),
      tail_gen,
      fn(near_limit, pad, extra, tail) {
        let unit_bytes = string.code_unit_size(pad)
        let prefix = case near_limit {
          True -> {
            let count = int.max(0, { budget - 8 } / unit_bytes)
            string.repeat(pad, count) <> string.repeat("a", extra)
          }
          False -> string.repeat(pad, extra)
        }
        prefix <> tail
      },
    )

  use body <- albedo_property.run(120, case_gen)
  let actual = ledger.bounded_body(body)
  assert string.code_unit_size(actual) <= input.max_body_bytes
  assert albedo_bytes.utf8(<<actual:utf8>>) == Ok(actual)

  case string.code_unit_size(body) <= input.max_body_bytes {
    True -> {
      assert actual == body
    }
    False -> {
      assert string.ends_with(actual, truncation_suffix)
      let kept_len =
        string.code_unit_size(actual) - string.code_unit_size(truncation_suffix)
      let assert Ok(kept_bytes) = bit_array.slice(<<actual:utf8>>, 0, kept_len)
      let assert Ok(kept) = bit_array.to_string(kept_bytes)
      assert string.starts_with(body, kept)
      assert string.code_unit_size(kept) <= budget
      let rest_len = string.code_unit_size(body) - kept_len
      let assert Ok(rest_bytes) =
        bit_array.slice(<<body:utf8>>, kept_len, rest_len)
      let assert Ok(rest_text) = bit_array.to_string(rest_bytes)
      let assert [next_cp, ..] = string.to_utf_codepoints(rest_text)
      let next_bytes =
        string.code_unit_size(string.from_utf_codepoints([next_cp]))
      assert string.code_unit_size(kept) + next_bytes > budget
    }
  }
}
