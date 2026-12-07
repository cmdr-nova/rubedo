//// Range requests (RFC 9110 section 14): the part of a representation a
//// `Range` header selects, for a server that serves one byte range at a time.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/result
import gleam/string

/// What to answer a `Range` header with.
pub type Selection {
  /// 200 with the whole representation. The header names another unit, is
  /// not valid syntax, or asks for more than one range, and RFC 9110 lets a
  /// server ignore all of those. A suffix range of an empty representation is
  /// satisfiable but selects no bytes, which no `Content-Range` can name.
  Whole
  /// 206 with bytes `first` to `last`, both inclusive.
  Part(first: Int, last: Int)
  /// 416 with `Content-Range: bytes */<length>`. The one range starts at or
  /// past the end, or is a zero-length suffix.
  Unsatisfiable
}

/// What a `Range` field value selects from a representation of `length`
/// bytes. The unit is matched without regard to case, and whitespace around
/// a range and empty list elements are skipped, as RFC 9110 asks of a
/// recipient.
pub fn select(header: String, length: Int) -> Selection {
  case string.split_once(trim_whitespace(header), "=") {
    Ok(#(unit, set)) ->
      case string.lowercase(unit) {
        "bytes" -> range_set(set, length)
        _ -> Whole
      }
    Error(Nil) -> Whole
  }
}

fn range_set(set: String, length: Int) -> Selection {
  let ranges =
    string.split(set, ",")
    |> list.map(trim_whitespace)
    |> list.filter(fn(range) { range != "" })
  case ranges {
    [range] -> one_range(range, length) |> result.unwrap(Whole)
    _ -> Whole
  }
}

fn one_range(range: String, length: Int) -> Result(Selection, Nil) {
  use #(first, last) <- result.try(string.split_once(range, "-"))
  case first, last {
    "", suffix -> {
      use suffix <- result.map(digits(suffix))
      case suffix, length {
        0, _ -> Unsatisfiable
        _, 0 -> Whole
        _, _ -> Part(int.max(0, length - suffix), length - 1)
      }
    }
    first, "" -> {
      use first <- result.map(digits(first))
      case first < length {
        True -> Part(first, length - 1)
        False -> Unsatisfiable
      }
    }
    first, last -> {
      use first <- result.try(digits(first))
      use last <- result.try(digits(last))
      case last < first, first < length {
        True, _ -> Error(Nil)
        False, True -> Ok(Part(first, int.min(last, length - 1)))
        False, False -> Ok(Unsatisfiable)
      }
    }
  }
}

/// A position: one or more ASCII digits, nothing else. `int.parse` would
/// also take a sign.
fn digits(text: String) -> Result(Int, Nil) {
  let all_digits =
    text != ""
    && list.all(string.to_graphemes(text), fn(char) {
      string.contains("0123456789", char)
    })
  case all_digits {
    True -> int.parse(text)
    False -> Error(Nil)
  }
}

/// Strip optional whitespace, which RFC 9110 limits to spaces and tabs.
fn trim_whitespace(text: String) -> String {
  case text {
    " " <> rest | "\t" <> rest -> trim_whitespace(rest)
    _ -> trim_end(text)
  }
}

fn trim_end(text: String) -> String {
  let bytes = bit_array.from_string(text)
  bit_array.slice(bytes, 0, kept(bytes, bit_array.byte_size(bytes)))
  |> result.try(bit_array.to_string)
  |> result.unwrap(text)
}

/// The byte length of `bytes` up to `size` without its trailing spaces and
/// tabs, which are one byte each in UTF-8.
fn kept(bytes: BitArray, size: Int) -> Int {
  case bit_array.slice(bytes, size - 1, 1) {
    Ok(<<" ">>) | Ok(<<"\t">>) -> kept(bytes, size - 1)
    _ -> size
  }
}
