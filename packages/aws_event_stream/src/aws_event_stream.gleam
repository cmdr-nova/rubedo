//// A bounded incremental decoder for the AWS event-stream framing
//// (`application/vnd.amazon.eventstream`), which Amazon Bedrock, Kinesis,
//// Transcribe and S3 Select use to stream responses.
////
//// The decoder checks a frame's prelude before retaining the frame, then its
//// message CRC and typed headers before exposing any payload. Feed it chunks
//// as they arrive, in any sizes, and call `finish` at end of input, which
//// must fall on a frame boundary.
////
//// ```gleam
//// let decoder = aws_event_stream.new()
//// use #(decoder, messages) <- result.try(aws_event_stream.feed(decoder, chunk))
//// // ...more chunks...
//// use Nil <- result.try(aws_event_stream.finish(decoder))
//// ```

import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/result

/// The protocol's largest message.
const max_message_bytes = 16_777_216

/// The protocol's largest header section.
const max_header_bytes = 131_072

pub opaque type Decoder {
  Decoder(phase: Phase, limit: Int)
}

type Phase {
  Prelude(bytes: BitArray)
  Frame(
    total_bytes: Int,
    header_bytes: Int,
    blocks: List(BitArray),
    fragments: List(BitArray),
    fragment_count: Int,
    received: Int,
  )
}

/// A header's typed value, as the wire encodes it. Integers are signed.
pub type HeaderValue {
  HeaderBool(Bool)
  HeaderByte(Int)
  HeaderShort(Int)
  HeaderInt(Int)
  HeaderLong(Int)
  HeaderBytes(BitArray)
  HeaderString(String)
  /// Milliseconds since the Unix epoch.
  HeaderTimestamp(Int)
  HeaderUuid(BitArray)
}

/// One decoded message: its headers in wire order, names distinct, and its
/// payload bytes.
pub type Message {
  Message(headers: List(#(String, HeaderValue)), payload: BitArray)
}

/// Why input could not be framed. Each is final: the decoder that returned it
/// cannot continue.
pub type FrameError {
  /// A message or its header section exceeds the decoder's size limit.
  TooLarge
  /// A chunk holds a number of bits that is not a multiple of eight.
  NotByteAligned
  /// A prelude's total length is smaller than the framing alone needs.
  LengthBelowFraming
  /// A prelude's header length exceeds what its total length leaves room for.
  HeadersExceedMessage
  PreludeChecksumMismatch
  MessageChecksumMismatch
  /// A header's name is empty, or its name or type byte is cut short.
  TruncatedHeaderName
  HeaderNameNotUtf8
  DuplicateHeader(name: String)
  UnknownHeaderType(type_byte: Int)
  /// A header's value is shorter than its type or length says.
  TruncatedHeaderValue
  StringHeaderNotUtf8
  /// Input ended part-way through a frame.
  EndedInsideFrame
}

/// Why `string_header` found no string.
pub type HeaderError {
  MissingHeader(name: String)
  NotAString(name: String)
}

/// A decoder bounded by the protocol's 16 MiB message limit.
pub fn new() -> Decoder {
  new_with_limit(max_message_bytes)
}

/// A decoder that refuses any message, frame and header bytes included, longer
/// than `max_bytes`. The protocol's 16 MiB maximum still applies when
/// `max_bytes` is larger. Panics when `max_bytes` is below 16, the size of an
/// empty message.
pub fn new_with_limit(max_bytes: Int) -> Decoder {
  use <- bool.lazy_guard(when: max_bytes < 16, return: fn() {
    // nolint: avoid_panic -- Documented public non-Result constructor rejects invalid limit < 16.
    panic as "event-stream max_bytes must be >= 16"
  })
  Decoder(Prelude(<<>>), int.min(max_bytes, max_message_bytes))
}

/// Decode `chunk`, which can end anywhere or contain several frames, and return
/// the messages it completes in order. An error discards every message of this
/// call, so a corrupt frame later in a chunk cannot let earlier ones through.
pub fn feed(
  decoder: Decoder,
  chunk: BitArray,
) -> Result(#(Decoder, List(Message)), FrameError) {
  case bit_array.bit_size(chunk) % 8 {
    0 -> scan(decoder.phase, decoder.limit, chunk, [])
    _ -> Error(NotByteAligned)
  }
}

/// Check that the input ended on a frame boundary.
pub fn finish(decoder: Decoder) -> Result(Nil, FrameError) {
  case decoder.phase {
    Prelude(<<>>) -> Ok(Nil)
    _ -> Error(EndedInsideFrame)
  }
}

/// The string value of the header `name`. A missing header and a header of
/// another type are distinct failures.
pub fn string_header(
  message: Message,
  name: String,
) -> Result(String, HeaderError) {
  case list.find(message.headers, fn(header) { header.0 == name }) {
    Ok(#(_, HeaderString(value))) -> Ok(value)
    Ok(_) -> Error(NotAString(name))
    Error(_) -> Error(MissingHeader(name))
  }
}

/// The payload as text, or an error when it is not valid UTF-8. Framing
/// guarantees only bytes; decoding a JSON payload stays with the caller.
pub fn payload_text(message: Message) -> Result(String, Nil) {
  utf8(message.payload)
}

/// A sentence describing `error`, for logs and error reports.
pub fn describe(error: FrameError) -> String {
  case error {
    TooLarge -> "event-stream message exceeds the size limit"
    NotByteAligned -> "event-stream chunk is not byte aligned"
    LengthBelowFraming ->
      "event-stream message length is smaller than its framing"
    HeadersExceedMessage -> "event-stream headers exceed the message length"
    PreludeChecksumMismatch -> "event-stream prelude CRC mismatch"
    MessageChecksumMismatch -> "event-stream message CRC mismatch"
    TruncatedHeaderName ->
      "event-stream header name or type is truncated or empty"
    HeaderNameNotUtf8 -> "event-stream header name is not UTF-8"
    DuplicateHeader(_) -> "event-stream contains a duplicate header name"
    UnknownHeaderType(_) -> "event-stream header has an unknown value type"
    TruncatedHeaderValue -> "event-stream header value is truncated"
    StringHeaderNotUtf8 -> "event-stream string header is not UTF-8"
    EndedInsideFrame -> "event-stream ended inside a frame"
  }
}

fn scan(
  phase: Phase,
  limit: Int,
  chunk: BitArray,
  messages: List(Message),
) -> Result(#(Decoder, List(Message)), FrameError) {
  case phase {
    Prelude(prefix) -> scan_prelude(prefix, limit, chunk, messages)
    Frame(total, headers, blocks, fragments, count, received) ->
      scan_frame(
        total,
        headers,
        blocks,
        fragments,
        count,
        received,
        limit,
        chunk,
        messages,
      )
  }
}

fn scan_prelude(
  prefix: BitArray,
  limit: Int,
  chunk: BitArray,
  messages: List(Message),
) -> Result(#(Decoder, List(Message)), FrameError) {
  let needed = 12 - bit_array.byte_size(prefix)
  use <- bool.lazy_guard(
    when: bit_array.byte_size(chunk) < needed,
    return: fn() {
      Ok(#(
        Decoder(Prelude(compact(bit_array.append(prefix, chunk))), limit),
        list.reverse(messages),
      ))
    },
  )
  case chunk {
    <<part:bytes-size(needed), rest:bytes>> -> {
      let prelude = bit_array.append(prefix, part)
      use #(total, headers) <- result.try(check_prelude(prelude, limit))
      scan(Frame(total, headers, [], [prelude], 1, 12), limit, rest, messages)
    }
    _ -> Error(NotByteAligned)
  }
}

fn scan_frame(
  total: Int,
  headers: Int,
  blocks: List(BitArray),
  fragments: List(BitArray),
  count: Int,
  received: Int,
  limit: Int,
  chunk: BitArray,
  messages: List(Message),
) -> Result(#(Decoder, List(Message)), FrameError) {
  let needed = total - received
  let available = bit_array.byte_size(chunk)
  use <- bool.lazy_guard(when: available < needed, return: fn() {
    let #(blocks, fragments, count) =
      append_fragment(blocks, fragments, count, chunk)
    Ok(#(
      Decoder(
        Frame(total, headers, blocks, fragments, count, received + available),
        limit,
      ),
      list.reverse(messages),
    ))
  })
  case chunk {
    <<part:bytes-size(needed), rest:bytes>> -> {
      let tail = bit_array.concat(list.reverse([part, ..fragments]))
      let bytes = bit_array.concat(list.reverse([tail, ..blocks]))
      use message <- result.try(check_message(bytes, total, headers))
      scan(Prelude(<<>>), limit, rest, [message, ..messages])
    }
    _ -> Error(NotByteAligned)
  }
}

// Small fragments are joined into a block every 127, so a frame fed
// one byte at a time does not keep a list entry per byte.
fn append_fragment(
  blocks: List(BitArray),
  fragments: List(BitArray),
  count: Int,
  chunk: BitArray,
) -> #(List(BitArray), List(BitArray), Int) {
  case chunk {
    <<>> -> #(blocks, fragments, count)
    _ if count >= 127 -> {
      let block = bit_array.concat(list.reverse([chunk, ..fragments]))
      #([block, ..blocks], [], 0)
    }
    _ -> #(blocks, [compact(chunk), ..fragments], count + 1)
  }
}

fn check_prelude(
  bytes: BitArray,
  limit: Int,
) -> Result(#(Int, Int), FrameError) {
  case bytes {
    <<total:size(32), headers:size(32), checksum:size(32)>> ->
      validate_prelude(total, headers, checksum, limit)
    _ -> Error(LengthBelowFraming)
  }
}

fn validate_prelude(
  total: Int,
  headers: Int,
  checksum: Int,
  limit: Int,
) -> Result(#(Int, Int), FrameError) {
  use <- bool.guard(when: total < 16, return: Error(LengthBelowFraming))
  use <- bool.guard(
    when: total > limit || headers > max_header_bytes,
    return: Error(TooLarge),
  )
  use <- bool.guard(
    when: headers > total - 16,
    return: Error(HeadersExceedMessage),
  )
  use <- bool.guard(
    when: crc32(<<total:size(32), headers:size(32)>>) != checksum,
    return: Error(PreludeChecksumMismatch),
  )
  Ok(#(total, headers))
}

fn check_message(
  bytes: BitArray,
  total: Int,
  header_size: Int,
) -> Result(Message, FrameError) {
  let content_size = total - 4
  case bytes {
    <<content:bytes-size(content_size), checksum:size(32)>> ->
      decode_message_content(content, checksum, total, header_size)
    _ -> Error(LengthBelowFraming)
  }
}

fn decode_message_content(
  content: BitArray,
  checksum: Int,
  total: Int,
  header_size: Int,
) -> Result(Message, FrameError) {
  use <- bool.guard(
    when: crc32(content) != checksum,
    return: Error(MessageChecksumMismatch),
  )
  let payload_size = total - header_size - 16
  case content {
    <<
      _:bytes-size(12),
      headers:bytes-size(header_size),
      payload:bytes-size(payload_size),
    >> -> {
      use headers <- result.try(read_headers(headers, dict.new(), []))
      Ok(Message(headers, compact(payload)))
    }
    _ -> Error(HeadersExceedMessage)
  }
}

fn read_headers(
  bytes: BitArray,
  seen: Dict(String, Nil),
  headers: List(#(String, HeaderValue)),
) -> Result(List(#(String, HeaderValue)), FrameError) {
  case bytes {
    <<>> -> Ok(list.reverse(headers))
    <<length, name:bytes-size(length), kind, rest:bytes>> if length > 0 -> {
      use name <- result.try(
        utf8(name) |> result.replace_error(HeaderNameNotUtf8),
      )
      case dict.has_key(seen, name) {
        True -> Error(DuplicateHeader(name))
        False -> {
          use #(value, rest) <- result.try(read_value(kind, rest))
          read_headers(rest, dict.insert(seen, name, Nil), [
            #(name, value),
            ..headers
          ])
        }
      }
    }
    _ -> Error(TruncatedHeaderName)
  }
}

fn read_value(
  kind: Int,
  bytes: BitArray,
) -> Result(#(HeaderValue, BitArray), FrameError) {
  use <- bool.guard(when: kind > 9, return: Error(UnknownHeaderType(kind)))
  case kind, bytes {
    0, _ -> Ok(#(HeaderBool(True), bytes))
    1, _ -> Ok(#(HeaderBool(False), bytes))
    2, <<value:signed-size(8), rest:bytes>> -> Ok(#(HeaderByte(value), rest))
    3, <<value:signed-size(16), rest:bytes>> -> Ok(#(HeaderShort(value), rest))
    4, <<value:signed-size(32), rest:bytes>> -> Ok(#(HeaderInt(value), rest))
    5, <<value:signed-size(64), rest:bytes>> -> Ok(#(HeaderLong(value), rest))
    6, <<length:size(16), value:bytes-size(length), rest:bytes>> ->
      Ok(#(HeaderBytes(compact(value)), rest))
    7, <<length:size(16), value:bytes-size(length), rest:bytes>> -> {
      use text <- result.try(
        utf8(value) |> result.replace_error(StringHeaderNotUtf8),
      )
      Ok(#(HeaderString(text), rest))
    }
    8, <<value:signed-size(64), rest:bytes>> ->
      Ok(#(HeaderTimestamp(value), rest))
    9, <<value:bytes-size(16), rest:bytes>> ->
      Ok(#(HeaderUuid(compact(value)), rest))
    _, _ -> Error(TruncatedHeaderValue)
  }
}

/// CRC-32 (IEEE 802.3) of the bytes, as the framing's checksums use.
@external(erlang, "erlang", "crc32")
fn crc32(bytes: BitArray) -> Int

/// Copy a small sub-binary only when retaining it would pin a much larger
/// allocation, such as the chunk a header or payload was cut from. Already
/// compact values are returned without copying.
fn compact(bytes: BitArray) -> BitArray {
  let size = bit_array.byte_size(bytes)
  case referenced_byte_size(bytes) > int.max(4096, size * 4) {
    True -> binary_copy(bytes)
    False -> bytes
  }
}

/// Validate UTF-8 in one runtime call and return the same bytes as a String.
/// `characters_to_binary` returns a valid binary as the same term, so nothing
/// is copied. `bit_array.to_string` makes one Gleam call per codepoint.
fn utf8(bytes: BitArray) -> Result(String, Nil) {
  use <- bool.guard(
    when: !is_binary(characters_to_binary(bytes)),
    return: Error(Nil),
  )
  Ok(unchecked_text(bytes))
}

@external(erlang, "binary", "referenced_byte_size")
fn referenced_byte_size(bytes: BitArray) -> Int

@external(erlang, "binary", "copy")
fn binary_copy(bytes: BitArray) -> BitArray

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(bytes: BitArray) -> Dynamic

@external(erlang, "erlang", "is_binary")
fn is_binary(value: Dynamic) -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn unchecked_text(bytes: BitArray) -> String
