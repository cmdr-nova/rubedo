//// Each format's header gives its MIME type and dimensions, and an image cut
//// short or encoded loosely is refused. albedo's kernel reads the same
//// headers in Python; albedo's parity tests hold the two to one answer, for
//// clips over fixtures from real encoders.

import albedo_image.{Image}
import albedo_image/clip
import gleam/bit_array
import gleam/list
import gleam/string
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

const limit = 5_242_880

/// A whole 2x3 PNG: signature, IHDR, and IEND, in 45 bytes.
const png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAAElFTkSuQmCC"

pub fn each_format_reads_its_header_and_a_cut_image_is_refused_test() -> Nil {
  let read = fn(data) {
    case albedo_image.inspect(data, limit) {
      Ok(Image(mime, width, height, _)) -> Ok(#(mime, width, height))
      Error(Nil) -> Error(Nil)
    }
  }
  [
    #(png, Ok(#("image/png", 2, 3))),
    #(
      "iVBORw0KGgoAAAANSUhEUgAACQAAAAS8CAIAAABW4yLd",
      // Stops before IEND.
      Error(Nil),
    ),
    #(
      "/9j/4AAQSkZJRgABAQAAAQABAAD/wAAICAHgAoAD/9k=",
      Ok(#("image/jpeg", 640, 480)),
    ),
    #("/9j/wgAICAu4D6AD/9k=", Ok(#("image/jpeg", 4000, 3000))),
    #(
      "/9j/4AAQSkZJRgABAQAAAQABAAD/wAAICAHgAoAD",
      // No end-of-image marker.
      Error(Nil),
    ),
    #("UklGRhYAAABXRUJQVlA4WAoAAAAAAAAAtwsAEwAA", Ok(#("image/webp", 3000, 20))),
    #("UklGRhIAAABXRUJQVlA4TAYAAAAvAMgDAAA=", Ok(#("image/webp", 2049, 16))),
    #(
      "UklGRhYAAABXRUJQVlA4IAoAAAAAAACdASqABzgE",
      Ok(#("image/webp", 1920, 1080)),
    ),
    #(
      "UklGRhIAAABXRUJQVlA4TAYAAAAvBEABAAAAAA==",
      // The RIFF size does not cover the file.
      Error(Nil),
    ),
    #("bm90IGFuIGltYWdlIGF0IGFsbA==", Error(Nil)),
  ]
  |> list.each(fn(case_) {
    assert read(case_.0) == case_.1
  })
}

pub fn canonical_base64_and_metadata_must_agree_test() -> Nil {
  assert albedo_image.inspect(png <> "AA==", limit)
    == Ok(Image("image/png", 2, 3, 46))
  assert albedo_image.inspect(png <> "AB==", limit) == Error(Nil)
  assert albedo_image.inspect(png <> "AAA=", limit)
    == Ok(Image("image/png", 2, 3, 47))
  assert albedo_image.inspect(png <> "AAB=", limit) == Error(Nil)
  assert albedo_image.inspect(png <> "AA==AAAA", limit) == Error(Nil)
  assert albedo_image.matches(png, Image("image/png", 2, 3, 45), limit)
  assert !albedo_image.matches(png, Image("image/png", 2, 4, 45), limit)
  assert !albedo_image.matches(png, Image("image/jpeg", 2, 3, 45), limit)
  assert !albedo_image.matches(png, Image("image/png", 2, 3, 46), limit)
  assert albedo_image.base64_alphabet(png <> "=AA=")
  assert !albedo_image.base64_alphabet(png <> "\n")
}

pub fn late_jpeg_headers_and_webp_riff_sizes_require_full_decode_test() -> Nil {
  let padding = bit_array.from_string(string.repeat("x", 60_000))
  let jpeg = <<
    0xFF,
    0xD8,
    0xFF,
    0xE0,
    60_002:size(16),
    padding:bits,
    0xFF,
    0xC0,
    8:size(16),
    8,
    3:size(16),
    2:size(16),
    3,
  >>
  assert albedo_image.matches(
    bit_array.base64_encode(jpeg, True),
    Image("image/jpeg", 2, 3, bit_array.byte_size(jpeg)),
    limit,
  )
  let chunks = <<
    "JUNK":utf8,
    60_000:little-size(32),
    padding:bits,
    "VP8L":utf8,
    6:little-size(32),
    0x2F,
    81_924:little-size(32),
    0,
  >>
  let size = 4 + bit_array.byte_size(chunks)
  let webp = <<"RIFF":utf8, size:little-size(32), "WEBP":utf8, chunks:bits>>
  assert albedo_image.matches(
    bit_array.base64_encode(webp, True),
    Image("image/webp", 5, 6, bit_array.byte_size(webp)),
    limit,
  )
  let bad_size = <<"RIFF":utf8, 4:little-size(32), "WEBP":utf8, chunks:bits>>
  assert albedo_image.inspect(bit_array.base64_encode(bad_size, True), limit)
    == Error(Nil)
}

pub fn the_decoded_size_limit_is_inclusive_test() -> Nil {
  let assert Ok(whole) = bit_array.base64_decode(png)
  let small = bit_array.byte_size(whole) + 100
  let padding = bit_array.from_string(string.repeat("x", 100))
  let bytes = <<whole:bits, padding:bits>>
  assert albedo_image.inspect(bit_array.base64_encode(bytes, True), small)
    == Ok(Image("image/png", 2, 3, small))
  assert albedo_image.inspect(bit_array.base64_encode(bytes, True), small - 1)
    == Error(Nil)
}

pub fn a_clip_is_read_only_where_media_may_go_and_matches_when_stored_test() -> Nil {
  let format = <<1:little-size(16), 1:little-size(16), 8000:little-size(32)>>
  let format = <<format:bits, 16_000:little-size(32), 2:little-size(16)>>
  let format = <<format:bits, 16:little-size(16)>>
  let chunks = <<
    "fmt ":utf8,
    16:little-size(32),
    format:bits,
    "data":utf8,
    4:little-size(32),
    0:size(32),
  >>
  let wav = <<"RIFF":utf8, 40:little-size(32), "WAVE":utf8, chunks:bits>>
  let data = bit_array.base64_encode(wav, True)
  assert albedo_image.inspect_media(data, limit)
    == Ok(Image("audio/wav", 0, 0, 48))
  assert albedo_image.inspect(data, limit) == Error(Nil)
  assert albedo_image.inspect_media(data, 47) == Error(Nil)
  assert albedo_image.matches(data, Image("audio/wav", 0, 0, 48), limit)
  assert !albedo_image.matches(data, Image("audio/mpeg", 0, 0, 48), limit)
  let cut = <<"RIFF":utf8, 44:little-size(32), "WAVE":utf8, chunks:bits>>
  assert albedo_image.inspect_media(bit_array.base64_encode(cut, True), limit)
    == Error(Nil)
}

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, a)

/// each fixture is a 1.5 second tone, but mp3 and aac headers also count the
/// frames the encoder pads with
pub fn a_clip_plays_as_long_as_its_container_says_test() -> Nil {
  [
    #("wav.wav", Ok(1500)),
    #("flac.flac", Ok(1500)),
    #("cbr.mp3", Ok(1656)),
    #("vbr.mp3", Ok(1656)),
    #("audio.m4a", Ok(1500)),
    #("adts.aac", Ok(1664)),
    #("video.mp4", Ok(1500)),
    #("opus.ogg", Error(Nil)),
    #("video.webm", Error(Nil)),
  ]
  |> list.each(fn(case_) {
    let assert Ok(bytes) = read_file("test/fixtures/clips/" <> case_.0)
    assert #(case_.0, clip.duration_ms(bytes)) == case_
  })
}
