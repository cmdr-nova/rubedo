//// Negotiation reads RFC 9110's quality syntax strictly, prefers the most
//// specific range that matches, and lets a named coding override `*`.

import albedo_web/accept.{Range}
import albedo_web/etag
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn ranges_read_their_quality_strictly_test() -> Nil {
  assert accept.parse("Text/HTML;Q=0.5, application/json, , */*;q=0")
    == Ok([
      Range("text/html", 500),
      Range("application/json", 1000),
      Range("*/*", 0),
    ])
  assert accept.parse_range("a/b;q=1.000") == Ok(Range("a/b", 1000))
  assert accept.parse_range("a/b;q=0.25") == Ok(Range("a/b", 250))
  assert accept.parse_range("a/b;level=1") == Ok(Range("a/b", 1000))
  assert accept.parse_range("a/b;q=1.5") == Error(Nil)
  assert accept.parse_range("a/b;q=0.2500") == Error(Nil)
  assert accept.parse_range("a/b;q=.5") == Error(Nil)
  assert accept.parse_range("a/b;q=0.5;q=0.5") == Error(Nil)
  assert accept.parse_range(";q=1") == Error(Nil)
  assert accept.parse("a/b, ;q=1") == Error(Nil)
}

pub fn the_most_specific_matching_range_decides_test() -> Nil {
  let assert Ok(ranges) =
    accept.parse("text/event-stream;q=0, text/*;q=0.8, */*;q=0.1")
  assert accept.media_quality(ranges, "text/event-stream") == 0
  assert accept.media_quality(ranges, "text/plain") == 800
  assert accept.media_quality(ranges, "application/json") == 100
  let assert Ok(ranges) = accept.parse("text/plain")
  assert accept.media_quality(ranges, "application/json") == 0
}

pub fn a_named_coding_overrides_the_wildcard_test() -> Nil {
  let assert Ok(ranges) = accept.parse("gzip, zstd;q=0, *;q=0.5")
  assert accept.coding_quality(ranges, "zstd") == 0
  assert accept.coding_quality(ranges, "gzip") == 1000
  assert accept.coding_quality(ranges, "br") == 500
  let assert Ok(ranges) = accept.parse("gzip")
  assert accept.coding_quality(ranges, "zstd") == 0
}

pub fn a_strong_tag_is_the_quoted_sha256_test() -> Nil {
  assert etag.strong("")
    == "\"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\""
}
