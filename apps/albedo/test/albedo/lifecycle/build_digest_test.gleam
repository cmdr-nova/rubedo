//// Cross-language identity fixtures catch a CLI that keeps a daemon after
//// package changes. Each case keeps albedo identical and changes only a
//// dependency's code, presence, or helper asset (also reached through a link).

import albedo/lifecycle/build_identity
import albedo_file
import gleam/bit_array
import gleam/list
import gleam/string
import gleeunit/should

pub fn tree_digest_matches_the_shared_fixture_test() -> Nil {
  let root = "test/fixtures/build-digest/"
  let assert Ok(bytes) = albedo_file.read(root <> "expected.txt")
  let assert Ok(expected) = bit_array.to_string(bytes)
  expected
  |> string.trim
  |> string.split("\n")
  |> list.each(fn(line) {
    let assert [name, digest] = string.split(line, " ")
    build_identity.tree_digest(root <> name <> "/albedo")
    |> should.equal(digest)
  })
}
