//// HTTP/1.1 response body framing for the streaming transport and its
//// connection pool: how a response's headers delimit its body, and the body
//// bytes in a buffer under that framing.
////
//// Constructors compile to the atoms and tuples the pool and transport keep
//// in their state, such as `done`, `{length, N}`, and `{chunked, size}`.

import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/string

/// What a client buffers before a response body at most: the head and the
/// trailers.
pub const max_head = 65_536

// The most a chunk-size line may hold.
const max_chunk_line = 1024

pub type Framing {
  /// The body has ended.
  Done
  /// The body ends when the server closes the connection.
  Close
  /// This many body bytes remain.
  Length(Int)
  Chunked(Chunk)
}

/// Chunked transfer coding: `Size` reads a chunk-size line, `Data` has N
/// bytes of chunk data left, `Crlf` ends a chunk, and `Trailers` skips
/// trailer lines.
pub type Chunk {
  Size
  Data(Int)
  Crlf
  Trailers
}

/// How a response with `status` and lowercase-named `headers` delimits its
/// body.
pub fn of(status: Int, headers: List(#(String, String))) -> Framing {
  case status {
    204 | 304 -> Done
    _ ->
      case has(headers, "transfer-encoding", "chunked") {
        True -> Chunked(Size)
        False ->
          case list.key_find(headers, "content-length") {
            Ok(value) -> {
              let #(size, rest) = to_integer(trim(value))
              case is_integer(size), rest == dynamic.string("") {
                True, True ->
                  case coerce(size) {
                    0 -> Done
                    size if size > 0 -> Length(size)
                    _ -> Close
                  }
                _, _ -> Close
              }
            }
            Error(Nil) -> Close
          }
      }
  }
}

/// Whether the server asked to close the connection after this response.
pub fn closing(headers: List(#(String, String))) -> Bool {
  list.any(headers, fn(header) {
    header.0 == "connection"
    && list.any(string.split(header.1, ","), fn(token) {
      string.lowercase(string.trim(token)) == "close"
    })
  })
}

// Whether any header named `name` contains `token`, case-insensitively.
fn has(headers: List(#(String, String)), name: String, token: String) -> Bool {
  list.any(headers, fn(header) {
    header.0 == name && find(lowercase(header.1), token) != coerce(Nomatch)
  })
}

/// The body bytes in `buffer`, the framing after them, and the bytes left
/// over for the next read, or why the body is malformed. Bytes after a
/// `Length` body are dropped.
pub fn unframe(
  framing: Framing,
  buffer: BitArray,
) -> Result(#(List(BitArray), Framing, BitArray), String) {
  case framing {
    Done -> Ok(#([], Done, <<>>))
    Close -> Ok(#(non_empty(buffer), Close, <<>>))
    Length(size) ->
      case bit_array.byte_size(buffer) {
        have if have >= size -> Ok(#([binary_part(buffer, 0, size)], Done, <<>>))
        have -> Ok(#(non_empty(buffer), Length(size - have), <<>>))
      }
    Chunked(chunk) -> chunks(chunk, buffer, [])
  }
}

fn non_empty(buffer: BitArray) -> List(BitArray) {
  case buffer {
    <<>> -> []
    _ -> [buffer]
  }
}

fn chunks(
  chunk: Chunk,
  buffer: BitArray,
  data: List(BitArray),
) -> Result(#(List(BitArray), Framing, BitArray), String) {
  case chunk {
    Data(size) ->
      case buffer {
        <<piece:bytes-size(size), rest:bytes>> ->
          chunks(Crlf, rest, [piece, ..data])
        <<>> -> Ok(#(list.reverse(data), Chunked(Data(size)), <<>>))
        _ ->
          Ok(
            #(
              list.reverse([buffer, ..data]),
              Chunked(Data(size - bit_array.byte_size(buffer))),
              <<>>,
            ),
          )
      }
    Crlf ->
      case buffer {
        <<"\r\n":utf8, rest:bytes>> -> chunks(Size, rest, data)
        <<>> | <<"\r":utf8>> -> Ok(#(list.reverse(data), Chunked(Crlf), buffer))
        _ -> Error("malformed chunk")
      }
    Size | Trailers -> line(chunk, buffer, data)
  }
}

fn line(
  chunk: Chunk,
  buffer: BitArray,
  data: List(BitArray),
) -> Result(#(List(BitArray), Framing, BitArray), String) {
  // A one-byte pattern is a memchr; a two-byte one is compiled per call.
  let found = match(buffer, <<"\n":utf8>>)
  case found == coerce(Nomatch) {
    True ->
      case bit_array.byte_size(buffer) {
        size if size > max_chunk_line && chunk == Size ->
          Error("chunk size line too long")
        size if size > max_head -> Error("trailers too large")
        _ -> Ok(#(list.reverse(data), Chunked(chunk), buffer))
      }
    False ->
      case element(1, found) {
        0 -> Error("malformed chunk line")
        at -> {
          let text_size = at - 1
          case buffer {
            <<text:bytes-size(text_size), "\r\n":utf8, rest:bytes>> ->
              case chunk {
                Trailers if at == 1 -> Ok(#(list.reverse(data), Done, rest))
                Trailers -> chunks(Trailers, rest, data)
                _ ->
                  case chunk_size(text, 0, 0) {
                    Ok(0) -> chunks(Trailers, rest, data)
                    Ok(size) -> chunks(Data(size), rest, data)
                    Error(Nil) -> Error("malformed chunk size")
                  }
              }
            _ -> Error("malformed chunk line")
          }
        }
      }
  }
}

// The hex size before any chunk extension; `digits` counts the digits read.
fn chunk_size(text: BitArray, size: Int, digits: Int) -> Result(Int, Nil) {
  case text {
    <<c, rest:bytes>> if c >= 0x30 && c <= 0x39 ->
      chunk_size(rest, size * 16 + c - 0x30, digits + 1)
    <<c, rest:bytes>> if c >= 0x61 && c <= 0x66 ->
      chunk_size(rest, size * 16 + c - 0x61 + 10, digits + 1)
    <<c, rest:bytes>> if c >= 0x41 && c <= 0x46 ->
      chunk_size(rest, size * 16 + c - 0x41 + 10, digits + 1)
    <<c, _:bytes>> if digits > 0 && { c == 0x3B || c == 0x20 || c == 0x09 } ->
      Ok(size)
    <<>> if digits > 0 -> Ok(size)
    _ -> Error(Nil)
  }
}

type Nomatch {
  Nomatch
}

@external(erlang, "binary", "match")
fn match(subject: BitArray, pattern: BitArray) -> Dynamic

@external(erlang, "binary", "part")
fn binary_part(subject: BitArray, start: Int, length: Int) -> BitArray

@external(erlang, "erlang", "element")
fn element(index: Int, tuple: Dynamic) -> Int

@external(erlang, "erlang", "is_integer")
fn is_integer(value: Dynamic) -> Bool

// OTP's `string` functions, which the content-length and token checks have
// always used: Unicode case folding, whitespace trimming, and a leading
// decimal integer with its unparsed rest.
@external(erlang, "string", "lowercase")
fn lowercase(text: String) -> String

@external(erlang, "string", "find")
fn find(text: String, pattern: String) -> Dynamic

@external(erlang, "string", "trim")
fn trim(text: String) -> String

@external(erlang, "string", "to_integer")
fn to_integer(text: String) -> #(Dynamic, Dynamic)

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
