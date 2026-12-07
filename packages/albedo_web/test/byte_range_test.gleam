//// A property renders `Range` headers from what they ask for and checks the
//// selection against RFC 9110 section 14 worked out over byte positions: a
//// range selects the positions of the representation it covers, an empty
//// selection is unsatisfiable, and syntax, units and range counts a server
//// that serves one range may ignore get the whole representation. The named
//// examples pin the RFC's own examples and the parser's fixed regressions.

import albedo_property
import albedo_web/byte_range.{Part, Unsatisfiable, Whole}
import gleam/int
import gleam/list
import gleam/string
import qcheck

/// One range-spec, before rendering.
type Spec {
  /// `first-last`. RFC 9110 calls it invalid when `last < first`.
  Span(first: Int, last: Int)
  /// `first-`
  From(first: Int)
  /// `-length`
  Suffix(length: Int)
}

type Ask {
  One(Spec)
  Several(List(Spec))
  OtherUnit(unit: String, spec: Spec)
  Malformed(header: String)
}

/// How a header is spelled, none of which changes what it asks for.
type Spelling {
  Spelling(unit: String, pad: String, empty_elements: Bool, zeros: Int)
}

type Case {
  Case(ask: Ask, spelling: Spelling, length: Int)
}

pub fn selection_matches_the_positions_a_range_covers_test() -> Nil {
  use generated <- albedo_property.run(500, case_generator())
  let Case(ask:, spelling:, length:) = generated
  let header = render(ask, spelling)
  assert byte_range.select(header, length) == expected(ask, length)
}

pub fn rfc_9110_examples_test() -> Nil {
  assert byte_range.select("bytes=0-499", 10_000) == Part(0, 499)
  assert byte_range.select("bytes=500-999", 10_000) == Part(500, 999)
  assert byte_range.select("bytes=-500", 10_000) == Part(9500, 9999)
  assert byte_range.select("bytes=9500-", 10_000) == Part(9500, 9999)
  assert byte_range.select("bytes=0-0,-1", 10_000) == Whole
  assert byte_range.select("bytes= 0-999, 4500-5499, -1000", 10_000) == Whole
}

/// The parser this replaced served each of these wrongly: a start past the
/// end and a zero-length suffix got 200, a signed position got 206, and
/// a unit in capitals or a trailing empty element was ignored.
pub fn regressions_test() -> Nil {
  assert byte_range.select("bytes=20-30", 20) == Unsatisfiable
  assert byte_range.select("bytes=20-", 20) == Unsatisfiable
  assert byte_range.select("bytes=-0", 20) == Unsatisfiable
  assert byte_range.select("bytes=0-0", 0) == Unsatisfiable
  assert byte_range.select("bytes=-1", 0) == Whole
  assert byte_range.select("bytes=+1-2", 20) == Whole
  assert byte_range.select("bytes=-+1", 20) == Whole
  assert byte_range.select("Bytes=1-2", 20) == Part(1, 2)
  assert byte_range.select("bytes=1-2,", 20) == Part(1, 2)
}

fn expected(ask: Ask, length: Int) -> byte_range.Selection {
  case ask {
    One(Span(first:, last:)) if last < first -> Whole
    One(spec) ->
      case list.filter(positions(length), covers(spec, length, _)) {
        [] ->
          case spec, length {
            Suffix(n), 0 if n > 0 -> Whole
            _, _ -> Unsatisfiable
          }
        [first, ..rest] -> Part(first, list.fold(rest, first, int.max))
      }
    Several(_) | OtherUnit(..) | Malformed(_) -> Whole
  }
}

fn covers(spec: Spec, length: Int, position: Int) -> Bool {
  case spec {
    Span(first:, last:) -> first <= position && position <= last
    From(first:) -> first <= position
    Suffix(length: suffix) -> position >= length - suffix
  }
}

fn positions(length: Int) -> List(Int) {
  count_down(length - 1, [])
}

fn count_down(position: Int, below: List(Int)) -> List(Int) {
  case position < 0 {
    True -> below
    False -> count_down(position - 1, [position, ..below])
  }
}

fn render(ask: Ask, spelling: Spelling) -> String {
  let Spelling(unit:, pad:, empty_elements:, zeros:) = spelling
  let set = fn(specs) {
    let elements = list.map(specs, render_spec(_, zeros))
    let elements = case empty_elements {
      True -> list.flatten([[""], elements, [""]])
      False -> elements
    }
    string.join(elements, pad <> "," <> pad)
  }
  case ask {
    One(spec) -> unit <> "=" <> pad <> set([spec]) <> pad
    Several(specs) -> unit <> "=" <> set(specs)
    OtherUnit(unit:, spec:) -> unit <> "=" <> set([spec])
    Malformed(header) -> header
  }
}

fn render_spec(spec: Spec, zeros: Int) -> String {
  let position = fn(n) { string.repeat("0", zeros) <> int.to_string(n) }
  case spec {
    Span(first:, last:) -> position(first) <> "-" <> position(last)
    From(first:) -> position(first) <> "-"
    Suffix(length:) -> "-" <> position(length)
  }
}

fn case_generator() -> qcheck.Generator(Case) {
  use length <- qcheck.bind(
    qcheck.from_weighted_generators(#(3, qcheck.bounded_int(0, 3)), [
      #(5, qcheck.bounded_int(0, 300)),
    ]),
  )
  qcheck.map2(ask_generator(length), spelling_generator(), fn(ask, spelling) {
    Case(ask:, spelling:, length:)
  })
}

fn ask_generator(length: Int) -> qcheck.Generator(Ask) {
  let spec = spec_generator(length)
  qcheck.from_weighted_generators(#(12, qcheck.map(spec, One)), [
    #(
      2,
      qcheck.generic_list(spec, qcheck.bounded_int(2, 4)) |> qcheck.map(Several),
    ),
    #(
      1,
      qcheck.map2(
        qcheck.from_generators(qcheck.return("items"), [
          qcheck.return("byte"),
          qcheck.return("bytess"),
          qcheck.return("none"),
          qcheck.return(""),
        ]),
        spec,
        OtherUnit,
      ),
    ),
    #(2, qcheck.map(malformed_generator(), Malformed)),
  ])
}

/// Positions cluster around the ends of the representation, with an
/// occasional number past any machine word.
fn spec_generator(length: Int) -> qcheck.Generator(Spec) {
  let position =
    qcheck.from_weighted_generators(#(6, qcheck.bounded_int(0, length + 2)), [
      #(2, qcheck.bounded_int(int.max(0, length - 3), length + 3)),
      #(1, qcheck.bounded_int(0, 3)),
      #(
        1,
        qcheck.map(qcheck.bounded_int(0, 9), fn(n) {
          100_000_000_000_000_000_000 + n
        }),
      ),
    ])
  qcheck.from_weighted_generators(#(4, qcheck.map2(position, position, Span)), [
    #(2, qcheck.map(position, From)),
    #(2, qcheck.map(position, Suffix)),
  ])
}

fn spelling_generator() -> qcheck.Generator(Spelling) {
  qcheck.map4(
    qcheck.from_generators(qcheck.return("bytes"), [
      qcheck.return("Bytes"),
      qcheck.return("BYTES"),
    ]),
    qcheck.from_generators(qcheck.return(""), [
      qcheck.return(" "),
      qcheck.return("\t"),
      qcheck.return(" \t "),
    ]),
    qcheck.bool(),
    qcheck.bounded_int(0, 2),
    Spelling,
  )
}

/// Headers RFC 9110's grammar refuses, around a range that would otherwise
/// be served.
fn malformed_generator() -> qcheck.Generator(String) {
  let headers = [
    "bytes", "bytes=", "bytes=,", "bytes= , ,", "bytes=-", "=0-1", "bytes==0-1",
    "bytes 0-1", "bytes:0-1", "bytes =0-1", "bytes=0 -1", "bytes=0- 1",
    "bytes=+0-1", "bytes=0-+1", "bytes=-+1", "bytes=--1", "bytes=0--1",
    "bytes=0-1-2", "bytes=x-1", "bytes=0x1-2", "bytes=1e3-", "bytes=1.0-2",
    "bytes=0-1;q=1", "bytes=\u{0661}-\u{0662}", "bytes=\u{2212}1",
    "bytes=0\u{00A0}-1",
  ]
  let assert [first, ..rest] = list.map(headers, qcheck.return)
  qcheck.from_generators(first, rest)
}
