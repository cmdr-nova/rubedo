//// Scalar and grapheme limits differ on combining marks. A slice must also
//// release the large binary it came from, which only its referenced size
//// shows. Byte-bounded prefix slicing (`take_bytes`) is checked against a
//// codepoint-accumulating model across multibyte boundaries.

import albedo_bytes
import albedo_bytes/scalars
import albedo_property
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import qcheck

@external(erlang, "binary", "referenced_byte_size")
fn referenced_size(text: String) -> Int

pub fn scalar_slices_preserve_combining_marks_and_utf8_boundaries_test() -> Nil {
  let text = "a\u{0301}😀z"
  scalars.length(text) |> should.equal(4)
  scalars.chunks(text, 3) |> should.equal(["a\u{0301}😀", "z"])
  scalars.take(text, 2) |> should.equal("a\u{0301}")
  scalars.drop(text, 2) |> should.equal("😀z")
  scalars.tail(text, 2) |> should.equal("😀z")
  scalars.take(text, -1) |> should.equal("")
  scalars.drop(text, -1) |> should.equal(text)
  scalars.tail(text, -1) |> should.equal("")
  scalars.drop(text, 10) |> should.equal("")
  scalars.take("", 2) |> should.equal("")
  let large = string.repeat("😀", 100_000)
  let prefix = scalars.take(large, 1)
  let suffix = scalars.tail(large, 1)
  referenced_size(prefix) |> should.equal(4)
  referenced_size(suffix) |> should.equal(4)
}

pub fn take_bytes_matches_scalar_model_and_releases_parent_binary_test() -> Nil {
  let scalar_gen =
    qcheck.from_weighted_generators(#(3, qcheck.return("a")), [
      #(1, qcheck.return("Z")),
      #(2, qcheck.return("é")),
      #(2, qcheck.return("€")),
      #(2, qcheck.return("🙂")),
    ])
  let text_gen =
    albedo_property.sequence([#(1, scalar_gen)], 0, 40)
    |> qcheck.map(string.concat)
  let case_gen =
    qcheck.bind(text_gen, fn(text) {
      let max_limit = string.code_unit_size(text) + 5
      qcheck.map(qcheck.bounded_int(-5, max_limit), fn(max_bytes) {
        #(text, max_bytes)
      })
    })
  albedo_property.run(200, case_gen, fn(pair) {
    let #(text, max_bytes) = pair
    let actual = scalars.take_bytes(text, max_bytes)
    let expected = take_bytes_model(text, max_bytes)
    assert actual == expected
    assert string.code_unit_size(actual) <= int.max(0, max_bytes)
    assert albedo_bytes.utf8(<<actual:utf8>>) == Ok(actual)
  })

  // Memory-retention checks: neither partial slices nor full-slice copies pin
  // a 100k-scalar (400 KB) parent binary.
  let large = string.repeat("😀", 100_000)
  scalars.take_bytes(large, 0) |> should.equal("")
  scalars.take_bytes(large, 3) |> should.equal("")
  let one = scalars.take_bytes(large, 5)
  one |> should.equal("😀")
  referenced_size(one) |> should.equal(4)
  let prefix = scalars.take_bytes(large, 203)
  string.code_unit_size(prefix) |> should.equal(200)
  referenced_size(prefix) |> should.equal(200)

  let large_ref = referenced_size(large)
  let assert True = large_ref >= 400_000
  let assert Ok(sub_bytes) = bit_array.slice(<<large:utf8>>, 100_000, 200)
  let assert Ok(sub_text) = albedo_bytes.utf8(sub_bytes)
  referenced_size(sub_text) |> should.equal(large_ref)
  let copied = scalars.take_bytes(sub_text, 500)
  copied |> should.equal(sub_text)
  referenced_size(copied) |> should.equal(200)
}

fn take_bytes_model(text: String, max_bytes: Int) -> String {
  take_codepoints_within(string.to_utf_codepoints(text), max_bytes, 0, [])
}

fn take_codepoints_within(
  codepoints: List(UtfCodepoint),
  max_bytes: Int,
  used: Int,
  acc: List(UtfCodepoint),
) -> String {
  case codepoints {
    [] -> string.from_utf_codepoints(list.reverse(acc))
    [cp, ..rest] -> {
      let cp_bytes = string.code_unit_size(string.from_utf_codepoints([cp]))
      case used + cp_bytes <= max_bytes {
        True ->
          take_codepoints_within(rest, max_bytes, used + cp_bytes, [cp, ..acc])
        False -> string.from_utf_codepoints(list.reverse(acc))
      }
    }
  }
}
