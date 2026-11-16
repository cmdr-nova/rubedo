//// Binary framing failures depend on TCP segmentation and corrupt bytes;
//// daemon E2E cannot deterministically explore every split or typed header.
//// These tests drive the public decoder with independently CRC-framed fixtures.

import aws_event_stream as eventstream
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

@external(erlang, "erlang", "crc32")
fn crc32(bytes: BitArray) -> Int

fn frame(headers: BitArray, payload: BitArray) -> BitArray {
  let prelude = <<
    { bit_array.byte_size(headers) + bit_array.byte_size(payload) + 16 }:size(32),
    { bit_array.byte_size(headers) }:size(32),
  >>
  let content = <<
    prelude:bits,
    { crc32(prelude) }:size(32),
    headers:bits,
    payload:bits,
  >>
  <<content:bits, { crc32(content) }:size(32)>>
}

fn text_header(name: String, value: String) -> BitArray {
  let name_bytes = bit_array.from_string(name)
  let value_bytes = bit_array.from_string(value)
  <<
    { bit_array.byte_size(name_bytes) },
    name_bytes:bits,
    7,
    { bit_array.byte_size(value_bytes) }:size(16),
    value_bytes:bits,
  >>
}

fn payload() -> BitArray {
  bit_array.from_string("{\"text\":\"fox 🦊 café\"}")
}

fn event() -> BitArray {
  frame(
    bit_array.concat([
      text_header(":message-type", "event"),
      text_header(":event-type", "contentBlockDelta"),
      text_header(":content-type", "application/json"),
    ]),
    payload(),
  )
}

fn decode(
  bytes: BitArray,
) -> Result(List(eventstream.Message), eventstream.FrameError) {
  use #(decoder, messages) <- result.try(eventstream.feed(
    eventstream.new(),
    bytes,
  ))
  use _ <- result.try(eventstream.finish(decoder))
  Ok(messages)
}

fn check_message(message: eventstream.Message) -> Nil {
  assert eventstream.string_header(message, ":message-type") == Ok("event")
  assert eventstream.string_header(message, ":event-type")
    == Ok("contentBlockDelta")
  assert eventstream.string_header(message, ":content-type")
    == Ok("application/json")
  assert message.payload == payload()
  assert eventstream.payload_text(message) == Ok("{\"text\":\"fox 🦊 café\"}")
}

pub fn every_two_chunk_split_decodes_a_complete_frame_test() -> Nil {
  let bytes = event()
  int.range(0, bit_array.byte_size(bytes) + 1, with: Nil, run: fn(_, offset) {
    let assert <<first:bytes-size(offset), second:bytes>> = bytes
    let assert Ok(#(decoder, before)) =
      eventstream.feed(eventstream.new(), first)
    let assert Ok(#(decoder, after)) = eventstream.feed(decoder, second)
    let assert [message] = list.append(before, after)
    check_message(message)
    assert eventstream.finish(decoder) == Ok(Nil)
  })
}

fn single_bytes(
  decoder: eventstream.Decoder,
  bytes: BitArray,
  messages: List(eventstream.Message),
) -> #(eventstream.Decoder, List(eventstream.Message)) {
  case bytes {
    <<>> -> #(decoder, messages)
    <<byte, rest:bytes>> -> {
      let assert Ok(#(decoder, next)) = eventstream.feed(decoder, <<byte>>)
      single_bytes(decoder, rest, list.append(messages, next))
    }
    _ -> panic as "test fixture must contain complete bytes"
  }
}

pub fn one_byte_fragments_cross_fragment_block_boundaries_test() -> Nil {
  let large = bit_array.from_string("🦊" <> string.repeat("f", 1000))
  let bytes = frame(text_header(":message-type", "event"), large)
  let #(decoder, messages) = single_bytes(eventstream.new(), bytes, [])
  let assert [message] = messages
  assert message.payload == large
  assert eventstream.finish(decoder) == Ok(Nil)
}

pub fn coalesced_frames_keep_their_order_and_partial_trailer_test() -> Nil {
  let first = event()
  let second = frame(text_header(":event-type", "metadata"), <<1, 2, 3>>)
  let assert <<prefix:bytes-size(7), suffix:bytes>> = second
  let assert Ok(#(decoder, messages)) =
    eventstream.feed(eventstream.new(), <<
      first:bits,
      first:bits,
      prefix:bits,
    >>)
  let assert [one, two] = messages
  check_message(one)
  check_message(two)
  assert result.is_error(eventstream.finish(decoder))
  let assert Ok(#(decoder, [message])) = eventstream.feed(decoder, suffix)
  assert message.payload == <<1, 2, 3>>
  assert eventstream.string_header(message, ":event-type") == Ok("metadata")
  assert eventstream.finish(decoder) == Ok(Nil)
}

pub fn every_nonempty_incomplete_prefix_fails_at_eof_test() -> Nil {
  let bytes = event()
  int.range(1, bit_array.byte_size(bytes), with: Nil, run: fn(_, length) {
    let assert <<prefix:bytes-size(length), _:bytes>> = bytes
    let assert Ok(#(decoder, [])) = eventstream.feed(eventstream.new(), prefix)
    assert result.is_error(eventstream.finish(decoder))
  })
  assert eventstream.finish(eventstream.new()) == Ok(Nil)
}

pub fn lengths_and_budget_fail_before_receiving_frame_body_test() -> Nil {
  let cases = [
    #(0, 0),
    #(15, 0),
    #(16, 1),
    #(16_777_217, 0),
    #(200_000, 131_073),
  ]
  list.each(cases, fn(pair) {
    let prelude = <<pair.0:size(32), pair.1:size(32)>>
    assert result.is_error(
      eventstream.feed(eventstream.new(), <<
        prelude:bits,
        { crc32(prelude) }:size(32),
      >>),
    )
  })
  let bytes = event()
  let assert <<prelude:bytes-size(12), _:bytes>> = bytes
  assert result.is_error(eventstream.feed(
    eventstream.new_with_limit(16),
    prelude,
  ))
  let assert Ok(#(decoder, [message])) =
    eventstream.feed(
      eventstream.new_with_limit(bit_array.byte_size(bytes)),
      bytes,
    )
  check_message(message)
  assert eventstream.finish(decoder) == Ok(Nil)
  assert result.is_error(eventstream.feed(eventstream.new(), <<1:size(1)>>))
}

pub fn crc_corruption_in_prelude_payload_and_trailer_is_rejected_test() -> Nil {
  let bytes = event()
  let assert <<prelude:bytes-size(8), checksum:size(32), rest:bytes>> = bytes
  assert result.is_error(
    decode(<<prelude:bits, { checksum + 1 }:size(32), rest:bits>>),
  )
  let assert <<prefix:bytes-size(12), byte, rest:bytes>> = bytes
  assert result.is_error(decode(<<prefix:bits, { byte + 1 }, rest:bits>>))
  let assert <<_:size(32), headers:size(32), _:bytes>> = bytes
  let payload_offset = headers + 12
  let assert <<prefix:bytes-size(payload_offset), byte, rest:bytes>> = bytes
  assert result.is_error(decode(<<prefix:bits, { byte + 1 }, rest:bits>>))
  let last_offset = bit_array.byte_size(bytes) - 4
  let assert <<content:bytes-size(last_offset), checksum:size(32)>> = bytes
  assert result.is_error(decode(<<content:bits, { checksum + 1 }:size(32)>>))
  // A valid event before a corrupt coalesced event cannot escape this feed.
  assert result.is_error(
    eventstream.feed(eventstream.new(), <<
      bytes:bits,
      content:bits,
      0:size(32),
    >>),
  )
}

pub fn all_header_types_keep_signed_values_and_opaque_binary_data_test() -> Nil {
  let headers = <<
    1, 97, 0, 1, 98, 1, 1, 99, 2, -128:size(8), 1, 100, 3, -32_768:size(16), 1,
    101, 4, -2_147_483_648:size(32), 1, 102, 5,
    -9_223_372_036_854_775_808:size(64), 1, 103, 6, 3:size(16), 0, 255, 1, 1,
    104, 7, 0:size(16), 1, 105, 8, -1:size(64), 1, 106, 9, 0:size(128),
  >>
  let assert Ok([message]) = decode(frame(headers, <<>>))
  assert message.headers
    == [
      #("a", eventstream.HeaderBool(True)),
      #("b", eventstream.HeaderBool(False)),
      #("c", eventstream.HeaderByte(-128)),
      #("d", eventstream.HeaderShort(-32_768)),
      #("e", eventstream.HeaderInt(-2_147_483_648)),
      #("f", eventstream.HeaderLong(-9_223_372_036_854_775_808)),
      #("g", eventstream.HeaderBytes(<<0, 255, 1>>)),
      #("h", eventstream.HeaderString("")),
      #("i", eventstream.HeaderTimestamp(-1)),
      #("j", eventstream.HeaderUuid(<<0:size(128)>>)),
    ]
  assert eventstream.string_header(message, "a")
    == Error(eventstream.NotAString("a"))
  assert eventstream.string_header(message, "missing")
    == Error(eventstream.MissingHeader("missing"))
}

pub fn malformed_headers_cannot_hide_behind_valid_crcs_test() -> Nil {
  let truncated = eventstream.TruncatedHeaderValue
  let malformed = [
    #(<<0, 0>>, eventstream.TruncatedHeaderName),
    #(<<1>>, eventstream.TruncatedHeaderName),
    #(<<1, 97>>, eventstream.TruncatedHeaderName),
    #(<<1, 97, 10>>, eventstream.UnknownHeaderType(10)),
    #(<<1, 97, 2>>, truncated),
    #(<<1, 97, 3, 0>>, truncated),
    #(<<1, 97, 4, 0, 0, 0>>, truncated),
    #(<<1, 97, 5, 0>>, truncated),
    #(<<1, 97, 6, 0>>, truncated),
    #(<<1, 97, 6, 0, 2, 1>>, truncated),
    #(<<1, 97, 7, 0, 2, 1>>, truncated),
    #(<<1, 97, 8, 0>>, truncated),
    #(<<1, 97, 9, 0>>, truncated),
    #(<<1, 255, 0>>, eventstream.HeaderNameNotUtf8),
    #(<<1, 97, 7, 0, 1, 255>>, eventstream.StringHeaderNotUtf8),
    #(<<1, 97, 0, 1, 97, 1>>, eventstream.DuplicateHeader("a")),
  ]
  list.each(malformed, fn(fixture) {
    assert decode(frame(fixture.0, <<>>)) == Error(fixture.1)
  })
}

pub fn payload_utf8_validation_is_explicit_and_strict_test() -> Nil {
  list.each([<<255>>, <<0xED, 0xA0, 0x80>>, <<0xF0, 0x9F, 0xA6>>], fn(payload) {
    let assert Ok([message]) = decode(frame(<<>>, payload))
    assert result.is_error(eventstream.payload_text(message))
  })
  let assert Ok([message]) = decode(frame(<<>>, <<>>))
  assert eventstream.payload_text(message) == Ok("")
}
