//// What a base64 image says about itself: its MIME type and dimensions,
//// read from a PNG, JPEG or WebP header, and its decoded size. Nothing here
//// decodes the compressed image, so a payload that passes may still fail to
//// render.
////
//// Transport data must be canonical base64: no line breaks, padding only at
//// the end, and zero bits after the last character. The stream must be whole
//// too: an image cut short on its way in passes its header, and a reader
//// would refuse it later, on every use. A PNG's chunks run whole up to IEND,
//// a JPEG has its end-of-image marker after the frame header, and WebP's
//// RIFF size covers the file.

import albedo_image/clip
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/int
import gleam/result
import gleam/string

/// An image's MIME type, `image/png`, `image/jpeg` or `image/webp`, its
/// dimensions in pixels, and its size in decoded bytes.
pub type Image {
  Image(mime_type: String, width: Int, height: Int, bytes: Int)
}

/// The image canonical base64 `data` encodes, when it is a whole PNG, JPEG
/// or WebP of at most `max_bytes` decoded bytes. This decodes the base64
/// without copying it to re-encode.
pub fn inspect(data: String, max_bytes: Int) -> Result(Image, Nil) {
  use size <- result.try(canonical_size(data, max_bytes))
  use bytes <- result.try(bit_array.base64_decode(data))
  use #(mime, width, height, rest) <- result.try(header(bytes))
  case complete(mime, rest) {
    True -> Ok(Image(mime, width, height, size))
    False -> Error(Nil)
  }
}

/// clips have no dimensions. width and height are 0.
pub fn inspect_media(data: String, max_bytes: Int) -> Result(Image, Nil) {
  use _ <- result.try(canonical_size(data, max_bytes))
  use bytes <- result.try(bit_array.base64_decode(data))
  inspect_media_bytes(bytes, max_bytes)
}

pub fn inspect_media_bytes(
  bytes: BitArray,
  max_bytes: Int,
) -> Result(Image, Nil) {
  let size = bit_array.byte_size(bytes)
  case size <= max_bytes {
    True -> media_header(bytes, size)
    False -> Error(Nil)
  }
}

fn media_header(bytes: BitArray, size: Int) -> Result(Image, Nil) {
  case header(bytes) {
    Ok(#(mime, width, height, rest)) ->
      case complete(mime, rest) {
        True -> Ok(Image(mime, width, height, size))
        False -> Error(Nil)
      }
    Error(Nil) ->
      clip.mime(bytes) |> result.map(fn(mime) { Image(mime, 0, 0, size) })
  }
}

/// Whether `data` is canonical base64 of `image.bytes` bytes, at most
/// `max_bytes`, with the header `image` describes. For data checked often,
/// such as stored rows read on every load: it decodes only a header prefix
/// when that holds the header, and does not check that the stream is whole.
/// WebP needs the whole RIFF size, and a JPEG may place its frame header
/// past the prefix, so those decode in full.
pub fn matches(data: String, image: Image, max_bytes: Int) -> Bool {
  case canonical_size(data, max_bytes) {
    Ok(size) if size == image.bytes && image.width == 0 && image.height == 0 ->
      decode_prefix(data)
      |> result.try(clip.kind)
      == Ok(image.mime_type)
    Ok(size) if size == image.bytes ->
      header_dimensions(data)
      == Ok(#(image.mime_type, image.width, image.height))
    _ -> False
  }
}

/// Whether `data` holds only base64 characters, with `=` allowed anywhere,
/// so that it needs no escaping in JSON. Use `inspect` or `matches` for a
/// canonical encoding.
pub fn base64_alphabet(data: String) -> Bool {
  charset(<<data:utf8>>, True)
}

/// Base64 characters read at a time when a header prefix may do.
const header_chars = 65_536

fn header_dimensions(data: String) -> Result(#(String, Int, Int), Nil) {
  case <<data:utf8>> {
    <<prefix:bytes-size(header_chars), rest:bytes>> if rest != <<>> ->
      case
        prefix
        |> bit_array.to_string
        |> result.try(bit_array.base64_decode)
        |> result.try(dimensions)
      {
        Ok(#("image/webp", _, _)) | Error(_) ->
          bit_array.base64_decode(data) |> result.try(dimensions)
        found -> found
      }
    _ -> bit_array.base64_decode(data) |> result.try(dimensions)
  }
}

fn decode_prefix(data: String) -> Result(BitArray, Nil) {
  case <<data:utf8>> {
    <<prefix:bytes-size(header_chars), _:bytes>> ->
      prefix |> bit_array.to_string |> result.try(bit_array.base64_decode)
    _ -> bit_array.base64_decode(data)
  }
}

fn canonical_size(data: String, max_bytes: Int) -> Result(Int, Nil) {
  let size = string.code_unit_size(data)
  use <- bool.guard(
    when: size < 4 || size > { max_bytes + 2 } / 3 * 4 || size % 4 != 0,
    return: Error(Nil),
  )
  let body = size - 4
  case <<data:utf8>> {
    <<head:bytes-size(body), last:bytes>> ->
      case charset(head, False), last {
        True, <<first, second, 61, 61>> ->
          quad_tail(<<first, second>>, second, 15, 1, body, max_bytes)
        True, <<first, second, third, 61>> ->
          quad_tail(<<first, second, third>>, third, 3, 2, body, max_bytes)
        True, <<_, _, _, fourth>> ->
          quad_tail(last, fourth, 0, 3, body, max_bytes)
        _, _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn quad_tail(
  prefix: BitArray,
  last: Int,
  mask: Int,
  extra: Int,
  body: Int,
  max_bytes: Int,
) -> Result(Int, Nil) {
  let size = body / 4 * 3 + extra
  case
    charset(prefix, False)
    && int.bitwise_and(base64_value(last), mask) == 0
    && size <= max_bytes
  {
    True -> Ok(size)
    False -> Error(Nil)
  }
}

fn charset(bytes: BitArray, padding: Bool) -> Bool {
  case bytes {
    <<>> -> True
    <<61, rest:bytes>> if padding -> charset(rest, padding)
    <<char, rest:bytes>> -> is_base64_char(char) && charset(rest, padding)
    _ -> False
  }
}

fn is_base64_char(char: Int) -> Bool {
  in_range(char, 65, 90)
  || in_range(char, 97, 122)
  || in_range(char, 48, 57)
  || char == 43
  || char == 47
}

fn in_range(value: Int, low: Int, high: Int) -> Bool {
  value >= low && value <= high
}

fn base64_value(char: Int) -> Int {
  use <- bool.guard(when: in_range(char, 65, 90), return: char - 65)
  use <- bool.guard(when: in_range(char, 97, 122), return: char - 97 + 26)
  use <- bool.guard(when: in_range(char, 48, 57), return: char - 48 + 52)
  case char {
    43 -> 62
    _ -> 63
  }
}

fn dimensions(bytes: BitArray) -> Result(#(String, Int, Int), Nil) {
  header(bytes)
  |> result.map(fn(found) { #(found.0, found.1, found.2) })
}

/// MIME type and dimensions, and the bytes `complete` needs to see the rest.
fn header(bytes: BitArray) -> Result(#(String, Int, Int, BitArray), Nil) {
  case bytes {
    <<0x89, "PNG":utf8, 13, 10, 26, 10, chunks:bytes>> ->
      case chunks {
        <<13:size(32), "IHDR":utf8, width:size(32), height:size(32), _:bytes>>
          if width > 0 && height > 0
        -> Ok(#("image/png", width, height, chunks))
        _ -> Error(Nil)
      }
    <<0xFF, 0xD8, rest:bytes>> -> jpeg(rest)
    <<"RIFF":utf8, size:little-size(32), "WEBP":utf8, chunks:bytes>> ->
      case size + 8 == bit_array.byte_size(bytes) {
        True ->
          webp(chunks)
          |> result.map(fn(found) { #(found.0, found.1, found.2, <<>>) })
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// Whether the bytes after the header finish the image. WebP's RIFF size
/// already covered the whole file.
fn complete(mime: String, rest: BitArray) -> Bool {
  case mime {
    "image/png" -> png_ends(rest)
    "image/jpeg" -> jpeg_ends(rest)
    _ -> True
  }
}

fn png_ends(chunks: BitArray) -> Bool {
  case chunks {
    <<0:size(32), "IEND":utf8, _:size(32), _:bytes>> -> True
    <<
      size:size(32),
      _:bytes-size(4),
      _:bytes-size(size),
      _:size(32),
      rest:bytes,
    >> -> png_ends(rest)
    _ -> False
  }
}

/// JPEG entropy data stuffs 0xFF, so it cannot forge this end marker.
fn jpeg_ends(bytes: BitArray) -> Bool {
  binary_match(bytes, <<0xFF, 0xD9>>) != atom.to_dynamic(atom.create("nomatch"))
}

@external(erlang, "binary", "match")
fn binary_match(subject: BitArray, pattern: BitArray) -> Dynamic

fn jpeg(bytes: BitArray) -> Result(#(String, Int, Int, BitArray), Nil) {
  case bytes {
    <<0xFF, rest:bytes>> -> jpeg_marker(rest)
    <<_, rest:bytes>> -> jpeg(rest)
    _ -> Error(Nil)
  }
}

fn jpeg_marker(bytes: BitArray) -> Result(#(String, Int, Int, BitArray), Nil) {
  case bytes {
    <<0xFF, rest:bytes>> -> jpeg_marker(rest)
    <<marker, rest:bytes>>
      if marker == 0xD8 || marker == 0x01 || marker >= 0xD0 && marker <= 0xD7
    -> jpeg(rest)
    <<marker, size:size(16), rest:bytes>> if size >= 2 ->
      case rest {
        <<payload:bytes-size(size - 2), tail:bytes>> ->
          jpeg_segment(marker, payload, tail)
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn jpeg_segment(
  marker: Int,
  payload: BitArray,
  tail: BitArray,
) -> Result(#(String, Int, Int, BitArray), Nil) {
  case marker {
    0xC0
    | 0xC1
    | 0xC2
    | 0xC3
    | 0xC5
    | 0xC6
    | 0xC7
    | 0xC9
    | 0xCA
    | 0xCB
    | 0xCD
    | 0xCE
    | 0xCF ->
      case payload {
        <<_, height:size(16), width:size(16), _:bytes>>
          if width > 0 && height > 0
        -> Ok(#("image/jpeg", width, height, tail))
        _ -> Error(Nil)
      }
    0xDA | 0xD9 -> Error(Nil)
    _ -> jpeg(tail)
  }
}

fn webp(bytes: BitArray) -> Result(#(String, Int, Int), Nil) {
  case bytes {
    <<
      "VP8X":utf8,
      10:little-size(32),
      _,
      _:size(24),
      width:little-size(24),
      height:little-size(24),
      _:bytes,
    >> -> Ok(#("image/webp", width + 1, height + 1))
    <<"VP8L":utf8, size:little-size(32), 0x2F, bits:little-size(32), _:bytes>>
      if size >= 5
    ->
      Ok(#(
        "image/webp",
        int.bitwise_and(bits, 0x3FFF) + 1,
        int.bitwise_and(int.bitwise_shift_right(bits, 14), 0x3FFF) + 1,
      ))
    <<
      "VP8 ":utf8,
      size:little-size(32),
      _:size(24),
      0x9D,
      0x01,
      0x2A,
      width_bits:little-size(16),
      height_bits:little-size(16),
      _:bytes,
    >>
      if size >= 10
    -> {
      let width = int.bitwise_and(width_bits, 0x3FFF)
      let height = int.bitwise_and(height_bits, 0x3FFF)
      case width > 0 && height > 0 {
        True -> Ok(#("image/webp", width, height))
        False -> Error(Nil)
      }
    }
    <<
      _:bytes-size(4),
      size:little-size(32),
      _:bytes-size(size),
      _:bytes-size(size % 2),
      tail:bytes,
    >> -> webp(tail)
    _ -> Error(Nil)
  }
}
