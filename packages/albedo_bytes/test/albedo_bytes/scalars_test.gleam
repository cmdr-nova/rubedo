//// Scalar and grapheme limits differ on combining marks. A slice must also
//// release the large binary it came from, which only its referenced size
//// shows.

import albedo_bytes/scalars
import gleam/string
import gleeunit/should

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
