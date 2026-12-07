//// The chunked request-body decoder (`http_api.decode_chunked`) against
//// RFC 9112 section 7.1 and the daemon's body limit.
////
//// The defects are a body changed by where TCP happened to split it, a chunk
//// over the limit whose payload is read before it is refused, trailers that
//// set framing or authorization fields, bytes after the body lost or folded
//// into it, and a crash on arbitrary client bytes. A socket cannot choose
//// its split points, so the end-to-end suite could only send a few bodies;
//// the decoder reads through a `receive` function, which here replays
//// generated wire bytes in generated pieces.

import albedo/http/http_api
import albedo_property
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/string
import qcheck.{type Generator}

type Chunk {
  Chunk(payload: BitArray, digits: Digits, extension: Bool)
}

/// How a chunk spells its size.
type Digits {
  Lower
  Upper
  Padded
}

type Body {
  Body(chunks: List(Chunk), trailers: List(String), after: BitArray)
}

fn chunk() -> Generator(Chunk) {
  qcheck.map3(
    qcheck.from_generators(qcheck.bounded_int(1, 20), [
      qcheck.bounded_int(200, 300),
    ])
      |> qcheck.map(fn(size) {
        // Payload bytes include CR and LF: only the size frames a chunk.
        bit_array.from_string(string.repeat("a\r\n", size / 3 + 1))
        |> bit_array.slice(0, size)
        |> unwrap
      }),
    qcheck.from_generators(qcheck.constant(Lower), [
      qcheck.constant(Upper),
      qcheck.constant(Padded),
    ]),
    qcheck.bool(),
    Chunk,
  )
}

fn unwrap(result: Result(a, Nil)) -> a {
  let assert Ok(value) = result
  value
}

fn body() -> Generator(Body) {
  qcheck.map3(
    qcheck.generic_list(chunk(), qcheck.bounded_int(0, 6)),
    qcheck.generic_list(
      qcheck.from_generators(qcheck.constant("x-checksum: abc"), [
        qcheck.constant("Expires: never"),
      ]),
      qcheck.bounded_int(0, 2),
    ),
    qcheck.from_generators(qcheck.constant(<<>>), [
      qcheck.constant(<<"GET / HTTP/1.1\r\n\r\n">>),
    ]),
    Body,
  )
}

fn size_line(chunk: Chunk) -> String {
  let size = bit_array.byte_size(chunk.payload)
  let digits = case chunk.digits {
    Lower -> string.lowercase(int.to_base16(size))
    Upper -> int.to_base16(size)
    Padded -> "000" <> int.to_base16(size)
  }
  case chunk.extension {
    True -> digits <> ";name=value"
    False -> digits
  }
}

fn encode(body: Body) -> BitArray {
  let chunks =
    list.map(body.chunks, fn(chunk) {
      bit_array.concat([
        bit_array.from_string(size_line(chunk) <> "\r\n"),
        chunk.payload,
        <<"\r\n">>,
      ])
    })
  let trailers = list.map(body.trailers, fn(line) { line <> "\r\n" })
  bit_array.concat(
    list.flatten([
      chunks,
      [bit_array.from_string("0\r\n" <> string.concat(trailers) <> "\r\n")],
      [body.after],
    ]),
  )
}

fn content(body: Body) -> BitArray {
  bit_array.concat(list.map(body.chunks, fn(chunk) { chunk.payload }))
}

/// Feed `wire` as `buffered` (its first `first` bytes) and then pieces of at
/// most `piece` bytes per receive, recording how many bytes were taken.
fn decode(
  wire: BitArray,
  first: Int,
  piece: Int,
  limit: Int,
) -> #(Result(#(BitArray, BitArray), http_api.ChunkError), Int) {
  let size = bit_array.byte_size(wire)
  let first = int.min(first, size)
  let assert Ok(buffered) = bit_array.slice(wire, 0, first)
  let assert Ok(rest) = bit_array.slice(wire, first, size - first)
  let key = "chunked_body_test"
  put(key, rest)
  put("taken", <<first:32>>)
  let receive = fn(amount: Int, _timeout: Int) -> Result(BitArray, Dynamic) {
    let left = get(key)
    let take = int.min(int.min(amount, piece), bit_array.byte_size(left))
    case take {
      0 -> Error(dynamic.nil())
      _ -> {
        let assert Ok(given) = bit_array.slice(left, 0, take)
        let assert Ok(kept) =
          bit_array.slice(left, take, bit_array.byte_size(left) - take)
        put(key, kept)
        let assert <<taken:32>> = get("taken")
        put("taken", <<{ taken + take }:32>>)
        Ok(given)
      }
    }
  }
  let decoded = http_api.decode_chunked(buffered, receive, limit)
  let assert <<taken:32>> = get("taken")
  #(decoded, taken)
}

@external(erlang, "erlang", "put")
fn erlang_put(key: String, value: BitArray) -> Dynamic

fn put(key: String, value: BitArray) -> Nil {
  let _ = erlang_put(key, value)
  Nil
}

@external(erlang, "erlang", "get")
fn get(key: String) -> BitArray

fn splits() -> Generator(#(Int, Int)) {
  qcheck.tuple2(qcheck.bounded_int(0, 400), qcheck.bounded_int(1, 64))
}

pub fn a_body_decodes_the_same_however_it_arrives_test() -> Nil {
  use #(body, #(first, piece)) <- albedo_property.run(
    300,
    qcheck.tuple2(body(), splits()),
  )
  let wire = encode(body)
  let #(decoded, _) = decode(wire, first, piece, 1_000_000)
  // Bytes after the trailers are the next request: kept, never body.
  let assert Ok(#(bytes, after)) = decoded
  assert bytes == content(body)
  // What follows is a prefix of the next request: whatever had arrived with
  // the body, and nothing the decoder had to wait for.
  assert bit_array.slice(body.after, 0, bit_array.byte_size(after)) == Ok(after)
}

/// The limit counts payload bytes. The chunk that would cross it is refused
/// from its size line, before any of its payload is read.
pub fn a_chunk_over_the_limit_is_refused_before_its_payload_test() -> Nil {
  use #(body, #(first, piece), cut) <- albedo_property.run(
    300,
    qcheck.tuple3(body(), splits(), qcheck.bounded_int(0, 2000)),
  )
  let total = bit_array.byte_size(content(body))
  let limit = case total {
    0 -> 0
    _ -> cut % total
  }
  let wire = encode(body)
  let #(decoded, taken) = decode(wire, first, piece, limit)
  case total > limit {
    False -> {
      let assert Ok(_) = decoded
      Nil
    }
    True -> {
      assert decoded == Error(http_api.TooLarge)
      // The crossing chunk's payload starts after its size line.
      let payload_start = crossing(body.chunks, limit, 0, 0)
      assert taken <= int.max(first, payload_start)
    }
  }
}

pub fn trailers_cannot_set_framing_or_authorization_test() -> Nil {
  [
    "Content-Length: 5",
    "transfer-encoding: chunked",
    "Authorization: x",
    "Host: y",
  ]
  |> list.each(fn(trailer) {
    let wire = encode(Body([], [trailer], <<>>))
    assert decode(wire, 1000, 64, 100).0 == Error(http_api.Malformed)
  })
}

/// Arbitrary client bytes end in a body or a refusal, never a crash.
pub fn arbitrary_bytes_never_crash_the_decoder_test() -> Nil {
  let noise =
    qcheck.from_generators(qcheck.byte_aligned_bit_array(), [
      qcheck.map(
        qcheck.list_from(
          qcheck.from_generators(qcheck.constant(<<"\r\n">>), [
            qcheck.constant(<<"0">>),
            qcheck.constant(<<"ff">>),
            qcheck.constant(<<";">>),
            qcheck.constant(<<"+A">>),
            qcheck.constant(<<"x: y">>),
            qcheck.byte_aligned_bit_array(),
          ]),
        ),
        bit_array.concat,
      ),
    ])
  use #(wire, #(first, piece)) <- albedo_property.run(
    500,
    qcheck.tuple2(noise, splits()),
  )
  let _ = decode(wire, first, piece, 4096)
  Nil
}

/// Where the payload of the first chunk that takes the body past `limit`
/// starts on the wire.
fn crossing(chunks: List(Chunk), limit: Int, offset: Int, seen: Int) -> Int {
  case chunks {
    [] -> offset
    [chunk, ..rest] -> {
      let line = string.code_unit_size(size_line(chunk)) + 2
      let size = bit_array.byte_size(chunk.payload)
      case seen + size > limit {
        True -> offset + line
        False -> crossing(rest, limit, offset + line + size + 2, seen + size)
      }
    }
  }
}
