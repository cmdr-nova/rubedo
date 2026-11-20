//// Catches framing bugs at exact byte splits that HTTP E2E cannot control.
////
//// A property generates whole streams (data, event, id, retry, comment and
//// unknown fields with multibyte text, LF, CRLF and CR endings, an optional
//// BOM) and requires every split into chunks to yield the events the stream
//// specifies. The named examples pin spec clauses the generator does not
//// aim at.

import albedo_property
import albedo_sse as sse
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import gleeunit
import qcheck

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn split_utf8_bom_and_crlf_test() -> Nil {
  let input = <<
    0xEF,
    0xBB,
    0xBF,
    ": heartbeat\r\nevent: update\r\ndata: hé\r\ndata: world\r\n\r\n":utf8,
  >>
  let chunks = bytes(input)
  let assert Ok(#(_, events)) =
    list.try_fold(chunks, #(sse.new(1024), []), fn(acc, chunk) {
      let #(parser, events) = acc
      use #(parser, next) <- result.try(sse.feed(parser, chunk))
      Ok(#(parser, list.append(events, next)))
    })
  assert events == [sse.Event("update", "hé\nworld")]
}

pub fn configured_limits_reject_incomplete_lines_test() -> Nil {
  assert sse.feed(sse.new(7), <<"data: xx">>) == Error(sse.EventTooLarge)
  assert sse.feed(sse.new(7), <<":1234567">>) == Error(sse.EventTooLarge)
}

pub fn invalid_utf8_is_a_typed_error_test() -> Nil {
  assert sse.feed(sse.new(1024), <<"data: ":utf8, 0xFF, "\n\n":utf8>>)
    == Error(sse.InvalidUtf8)
}

pub fn non_byte_aligned_input_is_a_typed_error_test() -> Nil {
  assert sse.feed(sse.new(1024), <<1:size(1)>>) == Error(sse.InvalidUtf8)
  let assert Ok(#(parser, [])) = sse.feed(sse.new(1024), <<"data: ">>)
  assert sse.feed(parser, <<1:size(1)>>) == Error(sse.InvalidUtf8)
}

pub fn flushes_unterminated_event_test() -> Nil {
  let assert Ok(#(parser, [])) = sse.feed(sse.new(1024), <<"data: [DONE]">>)
  assert sse.finish(parser) == Ok([sse.Event("", "[DONE]")])
}

pub fn event_ids_count_once_dispatched_and_retry_needs_digits_test() -> Nil {
  let assert Ok(#(parser, [sse.Event("", "one")])) =
    sse.feed(sse.new(1024), <<"retry: 250\nid: 7\ndata: one\n\nid: 8\n":utf8>>)
  assert sse.last_event_id(parser) == "7"
  assert sse.retry(parser) == option.Some(250)
  let assert Ok(#(parser, [sse.Event("", "")])) =
    sse.feed(parser, <<"retry: 1s\nid: x\u{0000}\ndata:\n\n":utf8>>)
  assert sse.last_event_id(parser) == "8"
  assert sse.retry(parser) == option.Some(250)
}

fn bytes(input: BitArray) -> List(BitArray) {
  case input {
    <<byte, rest:bytes>> -> [<<byte>>, ..bytes(rest)]
    _ -> []
  }
}

pub fn large_fragmented_line_is_assembled_without_changing_data_test() -> Nil {
  let payload = string.repeat("hé", 30_000)
  let input = bit_array.from_string("data: " <> payload <> "\n\n")
  assert decode_chunks(bytes(input), 100_000) == Ok([sse.Event("", payload)])
}

pub fn event_budget_counts_unknown_fields_but_excludes_comments_test() -> Nil {
  assert decode_chunks([<<": long comment\ndata: x\n\n">>], 14)
    == Ok([sse.Event("", "x")])
  assert decode_chunks([<<"data: x\nunknown\n\n">>], 13)
    == Error(sse.EventTooLarge)
}

pub fn malformed_event_name_and_split_invalid_utf8_test() -> Nil {
  let assert Error(sse.Malformed(_)) =
    decode_chunks([<<"event: bad":utf8, 0, "\ndata: x\n\n":utf8>>], 1024)
  assert decode_chunks([<<"data: ":utf8, 0xC3>>, <<"\n\n">>], 1024)
    == Error(sse.InvalidUtf8)
}

pub fn trailing_cr_and_exact_line_limit_test() -> Nil {
  assert decode_chunks([<<"data: x\r">>], 7) == Ok([sse.Event("", "x")])
  assert decode_chunks([<<"data: x">>, <<"x">>], 7) == Error(sse.EventTooLarge)
}

fn decode_chunks(
  chunks: List(BitArray),
  limit: Int,
) -> Result(List(sse.Event), sse.Error) {
  use #(parser, events) <- result.try(
    list.try_fold(chunks, #(sse.new(limit), []), fn(acc, chunk) {
      use #(parser, next) <- result.try(sse.feed(acc.0, chunk))
      Ok(#(parser, list.append(acc.1, next)))
    }),
  )
  use trailing <- result.try(sse.finish(parser))
  Ok(list.append(events, trailing))
}

pub fn bom_is_only_stripped_at_stream_start_test() -> Nil {
  assert decode_chunks(
      [
        <<>>,
        <<0xEF>>,
        <<>>,
        <<0xBB>>,
        <<0xBF>>,
        <<"data: ":utf8, 0xEF, 0xBB, 0xBF, "x\n\n":utf8>>,
      ],
      1024,
    )
    == Ok([sse.Event("", "\u{FEFF}x")])
  assert decode_chunks([<<>>, <<0xEF>>, <<0xBB>>, <<>>], 1024)
    == Error(sse.InvalidUtf8)
  assert decode_chunks([<<>>, <<>>], 1024) == Ok([])
}

pub fn fields_split_only_the_first_colon_and_strip_one_ascii_space_test() -> Nil {
  let assert Ok(#(_, events)) =
    sse.feed(sse.new(1024), <<
      "data:  first: second\ndata:\tthird\ndata\n\n":utf8,
    >>)
  assert events == [sse.Event("", " first: second\n\tthird\n")]
}

pub fn a_combining_mark_after_the_colon_is_field_data_test() -> Nil {
  let assert Ok(#(_, events)) =
    sse.feed(sse.new(1024), <<
      "event:\u{0301}update\ndata:\u{0301}: value\n\n":utf8,
    >>)
  assert events == [sse.Event("\u{0301}update", "\u{0301}: value")]
}

// ---- generated streams ------------------------------------------------------------

/// One line of a generated stream. Blank lines end an event.
type Line {
  Data(String)
  Name(String)
  Comment(String)
  Id(String)
  Retry(Int)
  Unknown(String)
  Blank
}

/// Field text: spaces, colons, two- to four-byte characters and a combining
/// mark, but no line break or NUL.
fn value() -> qcheck.Generator(String) {
  qcheck.string_from(
    qcheck.from_generators(qcheck.codepoint_from_strings("a", []), [
      qcheck.codepoint_from_strings(" ", []),
      qcheck.codepoint_from_strings(":", []),
      qcheck.codepoint_from_strings("é", ["€", "𝄞", "\u{0301}"]),
      qcheck.printable_ascii_codepoint(),
    ]),
  )
}

fn line() -> qcheck.Generator(Line) {
  qcheck.from_weighted_generators(#(5, qcheck.map(value(), Data)), [
    #(2, qcheck.map(value(), Name)),
    #(1, qcheck.map(value(), Comment)),
    #(1, qcheck.map(value(), Id)),
    #(1, qcheck.map(qcheck.bounded_int(0, 9999), Retry)),
    #(1, qcheck.map(value(), Unknown)),
    #(4, qcheck.constant(Blank)),
  ])
}

fn encode_line(line: Line) -> String {
  case line {
    Data(text) -> "data: " <> text
    Name(text) -> "event: " <> text
    Comment(text) -> ":" <> text
    Id(text) -> "id: " <> text
    Retry(n) -> "retry: " <> int.to_string(n)
    Unknown(text) -> "unknown: " <> text
    Blank -> ""
  }
}

/// The events the stream specifies: a blank line dispatches the data lines
/// since the last one, joined by newlines, under the last event name. This
/// parser also dispatches an event the input ends inside.
fn dispatched(lines: List(Line)) -> List(sse.Event) {
  let #(events, name, data) =
    list.fold(lines, #([], "", []), fn(state, line) {
      let #(events, name, data) = state
      case line {
        Data(text) -> #(events, name, [text, ..data])
        Name(text) -> #(events, text, data)
        Blank ->
          case data {
            [] -> #(events, "", [])
            _ -> #(
              [sse.Event(name, string.join(list.reverse(data), "\n")), ..events],
              "",
              [],
            )
          }
        _ -> state
      }
    })
  let events = case data {
    [] -> events
    _ -> [sse.Event(name, string.join(list.reverse(data), "\n")), ..events]
  }
  list.reverse(events)
}

/// The lines with line endings: each one LF, CRLF or CR. A blank line's LF
/// after a CR would read as one CRLF, so it takes a CR there instead.
fn encode(lines: List(Line), endings: List(Int), bom: Bool) -> BitArray {
  let #(text, _) =
    list.index_fold(lines, #("", ""), fn(state, line, index) {
      let #(text, previous) = state
      let ending = case
        list.drop(endings, index) |> list.first |> result.unwrap(0)
      {
        0 -> "\n"
        1 -> "\r\n"
        _ -> "\r"
      }
      let ending = case previous, line, ending {
        "\r", Blank, "\n" -> "\r"
        _, _, _ -> ending
      }
      #(text <> encode_line(line) <> ending, ending)
    })
  case bom {
    True -> <<0xEF, 0xBB, 0xBF, text:utf8>>
    False -> <<text:utf8>>
  }
}

/// `input` cut at `cuts`, with an empty chunk at each repeated cut.
fn split(input: BitArray, cuts: List(Int)) -> List(BitArray) {
  let size = bit_array.byte_size(input)
  let cuts =
    cuts
    |> list.map(fn(cut) { cut % { size + 1 } })
    |> list.sort(int.compare)
  let #(chunks, last) =
    list.fold(cuts, #([], 0), fn(state, cut) {
      let #(chunks, start) = state
      let assert Ok(chunk) = bit_array.slice(input, start, cut - start)
      #([chunk, ..chunks], cut)
    })
  let assert Ok(rest) = bit_array.slice(input, last, size - last)
  list.reverse([rest, ..chunks])
}

pub fn any_split_of_a_generated_stream_yields_its_events_test() -> Nil {
  let generator =
    qcheck.tuple4(
      qcheck.list_from(line()),
      qcheck.list_from(qcheck.bounded_int(0, 2)),
      qcheck.bool(),
      qcheck.list_from(qcheck.bounded_int(0, 100_000)),
    )
  use #(lines, endings, bom, cuts) <- albedo_property.run(400, generator)
  let input = encode(lines, endings, bom)
  let expected = Ok(dispatched(lines))
  assert decode_chunks([input], 1_000_000) == expected
  assert decode_chunks(split(input, cuts), 1_000_000) == expected
}
