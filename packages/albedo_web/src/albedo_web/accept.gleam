//// Accept and Accept-Encoding headers (RFC 9110 section 12.5): the media
//// ranges or content codings a client takes, each with a quality, and the
//// quality a client gives what a server offers.

import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/list
import gleam/result
import gleam/string

/// One element of an Accept-style header: its lowercase media range, such
/// as `text/*`, or content coding, such as `zstd`, and its quality in
/// thousandths, from 0 to 1000.
pub type Range {
  Range(name: String, quality: Int)
}

/// The elements of a comma-separated header. An empty element is skipped,
/// as RFC 9110 asks of a recipient, and a malformed one refuses the whole
/// header. Bound the header's size before calling this.
pub fn parse(header: String) -> Result(List(Range), Nil) {
  string.split(header, ",")
  |> list.map(string.trim)
  |> list.filter(fn(element) { element != "" })
  |> list.try_map(parse_range)
}

/// One element: a media range or coding, then parameters after `;`, of
/// which only `q` is read. An empty name, a quality that is not `0` to `1`
/// with at most three decimals, or two qualities refuse it.
pub fn parse_range(element: String) -> Result(Range, Nil) {
  let #(kind, parameters) = case string.split(string.lowercase(element), ";") {
    [kind, ..parameters] -> #(kind, parameters)
    [] -> #("", [])
  }
  let name = string.trim(kind)
  let qualities =
    list.filter_map(parameters, fn(parameter) {
      case string.split_once(string.trim(parameter), "=") {
        Ok(#("q", value)) -> Ok(string.trim(value))
        _ -> Error(Nil)
      }
    })
  case string.code_unit_size(name) > 0, qualities {
    False, _ -> Error(Nil)
    True, [] -> Ok(Range(name, 1000))
    True, [value] -> quality(value) |> result.map(Range(name, _))
    True, _ -> Error(Nil)
  }
}

/// The quality `ranges` give the media type `media`, such as
/// `application/json`: that of the most specific range matching it, the
/// exact type, then `type/*`, then `*/*`, and the highest among equally
/// specific ones. Zero when none matches, which a quality of zero also
/// means.
pub fn media_quality(ranges: List(Range), media: String) -> Int {
  let wildcard = case string.split_once(media, "/") {
    Ok(#(kind, _)) -> kind <> "/*"
    Error(Nil) -> media <> "/*"
  }
  let matches =
    list.filter_map(ranges, fn(range) {
      case range.name == media, range.name == wildcard, range.name == "*/*" {
        True, _, _ -> Ok(#(2, range.quality))
        _, True, _ -> Ok(#(1, range.quality))
        _, _, True -> Ok(#(0, range.quality))
        _, _, _ -> Error(Nil)
      }
    })
  let specificity =
    list.fold(matches, -1, fn(best, found) { int.max(best, found.0) })
  list.fold(matches, 0, fn(best, found) {
    case found.0 == specificity {
      True -> int.max(best, found.1)
      False -> best
    }
  })
}

/// The quality `ranges` give the content coding `coding`: the highest given
/// it by name, or when it is not named, the highest given `*`. Zero when
/// neither appears.
pub fn coding_quality(ranges: List(Range), coding: String) -> Int {
  let best = fn(name) {
    list.filter_map(ranges, fn(range) {
      case range.name == name {
        True -> Ok(range.quality)
        False -> Error(Nil)
      }
    })
    |> list.max(int.compare)
  }
  case best(coding), best("*") {
    Ok(named), _ -> named
    Error(Nil), Ok(any) -> any
    Error(Nil), Error(Nil) -> 0
  }
}

fn quality(value: String) -> Result(Int, Nil) {
  case value {
    "1" -> Ok(1000)
    "0" -> Ok(0)
    "1." <> rest -> parse_one_fraction(rest)
    "0." <> rest -> parse_zero_fraction(rest)
    _ -> Error(Nil)
  }
}

fn parse_one_fraction(rest: String) -> Result(Int, Nil) {
  use <- bool.guard(
    when: string.code_unit_size(rest) > 3
      || !all_bytes(rest, fn(byte) { byte == 0x30 }),
    return: Error(Nil),
  )
  Ok(1000)
}

fn parse_zero_fraction(rest: String) -> Result(Int, Nil) {
  let size = string.code_unit_size(rest)
  use <- bool.guard(
    when: size == 0
      || size > 3
      || !all_bytes(rest, fn(byte) { byte >= 0x30 && byte <= 0x39 }),
    return: Error(Nil),
  )
  int.parse(rest <> string.repeat("0", 3 - size))
}

fn all_bytes(text: String, accept: fn(Int) -> Bool) -> Bool {
  all_bytes_loop(bit_array.from_string(text), accept)
}

fn all_bytes_loop(bytes: BitArray, accept: fn(Int) -> Bool) -> Bool {
  case bytes {
    <<byte, rest:bytes>> -> accept(byte) && all_bytes_loop(rest, accept)
    _ -> True
  }
}
