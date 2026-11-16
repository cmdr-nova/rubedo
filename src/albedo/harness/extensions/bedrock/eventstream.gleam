//// Bounded incremental AWS event-stream framing. The decoder checks the
//// prelude before retaining a frame, then checks its message CRC and typed
//// headers before exposing any payload. EOF must end on a frame boundary.

import albedo/harness/sdk/bytes

import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/list
import gleam/result

const max_message_bytes = 16_777_216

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

pub type HeaderValue {
  HeaderBool(Bool)
  HeaderByte(Int)
  HeaderShort(Int)
  HeaderInt(Int)
  HeaderLong(Int)
  HeaderBytes(BitArray)
  HeaderString(String)
  HeaderTimestamp(Int)
  HeaderUuid(BitArray)
}

pub type Message {
  Message(headers: List(#(String, HeaderValue)), payload: BitArray)
}

/// Why a chunk could not be framed.
pub type FrameError {
  /// A message or its headers exceed the decoder's size limit.
  TooLarge
  Malformed(String)
}

pub fn new() -> Decoder {
  new_with_limit(max_message_bytes)
}

/// The caller's response-event budget includes frame and header bytes. The
/// protocol's 16 MiB maximum still applies when the caller supplies more.
pub fn new_with_limit(max_bytes: Int) -> Decoder {
  case max_bytes < 16 {
    True -> panic as "event-stream max_bytes must be >= 16"
    False -> Decoder(Prelude(<<>>), min(max_bytes, max_message_bytes))
  }
}

fn min(left: Int, right: Int) -> Int {
  case left < right {
    True -> left
    False -> right
  }
}

/// A chunk can end anywhere, or contain several frames. Errors discard all
/// frames in this feed, so a corrupt coalesced trailer cannot complete a turn.
pub fn feed(
  decoder: Decoder,
  chunk: BitArray,
) -> Result(#(Decoder, List(Message)), FrameError) {
  case bit_array.bit_size(chunk) % 8 {
    0 -> scan(decoder.phase, decoder.limit, chunk, [])
    _ -> Error(Malformed("event-stream chunk is not byte aligned"))
  }
}

fn scan(
  phase: Phase,
  limit: Int,
  chunk: BitArray,
  messages: List(Message),
) -> Result(#(Decoder, List(Message)), FrameError) {
  case phase {
    Prelude(prefix) -> {
      let needed = 12 - bit_array.byte_size(prefix)
      case bit_array.byte_size(chunk) < needed {
        True ->
          Ok(#(
            Decoder(
              Prelude(bytes.compact(bit_array.append(prefix, chunk))),
              limit,
            ),
            list.reverse(messages),
          ))
        False -> {
          let assert <<part:bytes-size(needed), rest:bytes>> = chunk
          let prelude = bit_array.append(prefix, part)
          use #(total, headers) <- result.try(check_prelude(prelude, limit))
          scan(
            Frame(total, headers, [], [prelude], 1, 12),
            limit,
            rest,
            messages,
          )
        }
      }
    }
    Frame(total, headers, blocks, fragments, count, received) -> {
      let needed = total - received
      let available = bit_array.byte_size(chunk)
      case available < needed {
        True -> {
          let #(blocks, fragments, count) = case chunk {
            <<>> -> #(blocks, fragments, count)
            _ if count >= 127 -> {
              let block = bit_array.concat(list.reverse([chunk, ..fragments]))
              #([block, ..blocks], [], 0)
            }
            _ -> #(blocks, [bytes.compact(chunk), ..fragments], count + 1)
          }
          Ok(#(
            Decoder(
              Frame(
                total,
                headers,
                blocks,
                fragments,
                count,
                received + available,
              ),
              limit,
            ),
            list.reverse(messages),
          ))
        }
        False -> {
          let assert <<part:bytes-size(needed), rest:bytes>> = chunk
          let tail = bit_array.concat(list.reverse([part, ..fragments]))
          let bytes = bit_array.concat(list.reverse([tail, ..blocks]))
          use message <- result.try(check_message(bytes, total, headers))
          scan(Prelude(<<>>), limit, rest, [message, ..messages])
        }
      }
    }
  }
}

fn check_prelude(
  bytes: BitArray,
  limit: Int,
) -> Result(#(Int, Int), FrameError) {
  let assert <<total:size(32), headers:size(32), checksum:size(32)>> = bytes
  case total < 16 {
    True ->
      Error(Malformed("event-stream message length is smaller than its framing"))
    False ->
      case total > limit || headers > max_header_bytes {
        True -> Error(TooLarge)
        False ->
          case headers > total - 16 {
            True ->
              Error(Malformed("event-stream headers exceed the message length"))
            False ->
              case
                bytes.crc32(<<total:size(32), headers:size(32)>>) == checksum
              {
                True -> Ok(#(total, headers))
                False -> Error(Malformed("event-stream prelude CRC mismatch"))
              }
          }
      }
  }
}

fn check_message(
  bytes: BitArray,
  total: Int,
  header_size: Int,
) -> Result(Message, FrameError) {
  let content_size = total - 4
  let assert <<content:bytes-size(content_size), checksum:size(32)>> = bytes
  case bytes.crc32(content) == checksum {
    False -> Error(Malformed("event-stream message CRC mismatch"))
    True -> {
      let payload_size = total - header_size - 16
      let assert <<
        _:bytes-size(12),
        headers:bytes-size(header_size),
        payload:bytes-size(payload_size),
        _:size(32),
      >> = bytes
      use headers <- result.try(read_headers(headers, dict.new(), []))
      Ok(Message(headers, bytes.compact(payload)))
    }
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
        bytes.utf8(name)
        |> result.replace_error(Malformed(
          "event-stream header name is not UTF-8",
        )),
      )
      case dict.has_key(seen, name) {
        True ->
          Error(Malformed("event-stream contains a duplicate header name"))
        False -> {
          use #(value, rest) <- result.try(read_value(kind, rest))
          read_headers(rest, dict.insert(seen, name, Nil), [
            #(name, value),
            ..headers
          ])
        }
      }
    }
    _ ->
      Error(Malformed("event-stream header name or type is truncated or empty"))
  }
}

fn read_value(
  kind: Int,
  bytes: BitArray,
) -> Result(#(HeaderValue, BitArray), FrameError) {
  case kind, bytes {
    0, _ -> Ok(#(HeaderBool(True), bytes))
    1, _ -> Ok(#(HeaderBool(False), bytes))
    2, <<value:signed-size(8), rest:bytes>> -> Ok(#(HeaderByte(value), rest))
    3, <<value:signed-size(16), rest:bytes>> -> Ok(#(HeaderShort(value), rest))
    4, <<value:signed-size(32), rest:bytes>> -> Ok(#(HeaderInt(value), rest))
    5, <<value:signed-size(64), rest:bytes>> -> Ok(#(HeaderLong(value), rest))
    6, <<length:size(16), value:bytes-size(length), rest:bytes>> ->
      Ok(#(HeaderBytes(bytes.compact(value)), rest))
    7, <<length:size(16), value:bytes-size(length), rest:bytes>> -> {
      use text <- result.try(
        bytes.utf8(value)
        |> result.replace_error(Malformed(
          "event-stream string header is not UTF-8",
        )),
      )
      Ok(#(HeaderString(text), rest))
    }
    8, <<value:signed-size(64), rest:bytes>> ->
      Ok(#(HeaderTimestamp(value), rest))
    9, <<value:bytes-size(16), rest:bytes>> ->
      Ok(#(HeaderUuid(bytes.compact(value)), rest))
    kind, _ if kind > 9 ->
      Error(Malformed("event-stream header has an unknown value type"))
    _, _ -> Error(Malformed("event-stream header value is truncated"))
  }
}

/// A missing header and a wrong header type are distinct protocol failures.
pub fn string_header(message: Message, name: String) -> Result(String, String) {
  case list.find(message.headers, fn(header) { header.0 == name }) {
    Ok(#(_, HeaderString(value))) -> Ok(value)
    Ok(_) -> Error("event-stream header is not a string: " <> name)
    Error(_) -> Error("event-stream is missing header: " <> name)
  }
}

/// JSON payload decoding remains the reducer's job. Framing guarantees only
/// bytes; this explicit helper rejects malformed UTF-8 before JSON parsing.
pub fn payload_text(message: Message) -> Result(String, String) {
  bytes.utf8(message.payload)
  |> result.replace_error("event-stream payload is not UTF-8")
}

pub fn finish(decoder: Decoder) -> Result(Nil, FrameError) {
  case decoder.phase {
    Prelude(<<>>) -> Ok(Nil)
    _ -> Error(Malformed("event-stream ended inside a frame"))
  }
}
