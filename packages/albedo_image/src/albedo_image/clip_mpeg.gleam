//// MPEG audio (MP3 and ADTS AAC) framing and duration helpers for `clip`.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/result

@internal
pub fn mime(bytes: BitArray) -> Result(String, Nil) {
  mpeg_audio(skip_id3(bytes))
}

@internal
pub fn kind(prefix: BitArray) -> Result(String, Nil) {
  case skip_id3(prefix) {
    <<0xFF, second, _:bytes>> -> frame_type(second)
    _ -> Error(Nil)
  }
}

@internal
pub fn duration_ms(bytes: BitArray) -> Result(Int, Nil) {
  let stream = skip_id3(bytes)
  case stream {
    <<0xFF, second, _:bytes>> ->
      case frame_type(second) {
        Ok("audio/mpeg") -> mp3_duration(stream)
        Ok("audio/aac") -> adts_duration(stream, 0, 0)
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn skip_id3(bytes: BitArray) -> BitArray {
  case bytes {
    <<
      "ID3":utf8,
      _,
      _,
      flags,
      0:size(1),
      a:size(7),
      0:size(1),
      b:size(7),
      0:size(1),
      c:size(7),
      0:size(1),
      d:size(7),
      rest:bytes,
    >> -> {
      let size = a * 2_097_152 + b * 16_384 + c * 128 + d
      let size = case int.bitwise_and(flags, 0x10) {
        0 -> size
        _ -> size + 10
      }
      case rest {
        <<_:bytes-size(size), tail:bytes>> -> tail
        _ -> <<>>
      }
    }
    _ -> bytes
  }
}

fn mpeg_audio(bytes: BitArray) -> Result(String, Nil) {
  case bytes {
    <<0xFF, second, rate:size(4), sample:size(2), _:size(2), _:bytes>> ->
      case frame_type(second) {
        Ok("audio/mpeg") if rate != 15 && sample != 3 -> Ok("audio/mpeg")
        Ok("audio/aac") ->
          case adts(bytes) {
            True -> Ok("audio/aac")
            False -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// adts shares the mpeg sync, and its layer bits are 0, which mp3 never uses.
fn frame_type(second: Int) -> Result(String, Nil) {
  let sync = int.bitwise_and(second, 0xE0) == 0xE0
  let version = int.bitwise_and(int.bitwise_shift_right(second, 3), 3)
  let layer = int.bitwise_and(int.bitwise_shift_right(second, 1), 3)
  case sync, version, layer {
    True, 3, 0 | True, 2, 0 -> Ok("audio/aac")
    True, version, 1 if version != 1 -> Ok("audio/mpeg")
    _, _, _ -> Error(Nil)
  }
}

fn adts(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<
      0xFFF:size(12),
      _:size(1),
      0:size(2),
      _:size(1),
      _:size(2),
      rate:size(4),
      _:size(8),
      length:size(13),
      _:bits,
    >>
      if rate < 13 && length >= 7
    ->
      case bytes {
        <<_:bytes-size(length), tail:bytes>> -> adts(tail)
        _ -> False
      }
    _ -> False
  }
}

fn mp3_duration(stream: BitArray) -> Result(Int, Nil) {
  case stream {
    <<
      0xFF,
      second,
      index:size(4),
      rate_index:size(2),
      _:size(2),
      mode:size(2),
      _:bits,
    >> -> {
      let version = int.bitwise_and(int.bitwise_shift_right(second, 3), 3)
      let mpeg1 = version == 3
      use kbps <- result.try(mp3_bitrate(mpeg1, index))
      use rate <- result.try(mp3_rate(version, rate_index))
      let samples = case mpeg1 {
        True -> 1152
        False -> 576
      }
      let side = case mpeg1, mode == 3 {
        True, True -> 17
        True, False -> 32
        False, True -> 9
        False, False -> 17
      }
      case stream {
        <<
          _:bytes-size(4),
          _:bytes-size(side),
          tag:bytes-size(4),
          flags:size(32),
          frames:size(32),
          _:bits,
        >>
          if { tag == <<"Xing">> || tag == <<"Info">> } && flags % 2 == 1
        -> Ok(frames * samples * 1000 / rate)
        _ -> Ok(bit_array.byte_size(stream) * 8 / kbps)
      }
    }
    _ -> Error(Nil)
  }
}

fn mp3_bitrate(mpeg1: Bool, index: Int) -> Result(Int, Nil) {
  let table = case mpeg1 {
    True -> [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
    False -> [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
  }
  case index {
    0 | 15 -> Error(Nil)
    _ -> list.drop(table, index - 1) |> list.first
  }
}

fn mp3_rate(version: Int, index: Int) -> Result(Int, Nil) {
  let rates = case version {
    3 -> [44_100, 48_000, 32_000]
    2 -> [22_050, 24_000, 16_000]
    _ -> [11_025, 12_000, 8000]
  }
  list.drop(rates, index) |> list.first
}

/// the field counts raw blocks minus one, and each block is 1024 samples.
fn adts_duration(bytes: BitArray, samples: Int, rate: Int) -> Result(Int, Nil) {
  case bytes {
    <<>> if rate > 0 -> Ok(samples * 1000 / rate)
    <<
      0xFFF:size(12),
      _:size(1),
      0:size(2),
      _:size(1),
      _:size(2),
      index:size(4),
      _:size(8),
      length:size(13),
      _:size(11),
      blocks:size(2),
      _:bits,
    >>
      if length >= 7
    ->
      case bytes, list.drop(adts_rates, index) |> list.first {
        <<_:bytes-size(length), tail:bytes>>, Ok(rate) ->
          adts_duration(tail, samples + 1024 * { blocks + 1 }, rate)
        _, _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

const adts_rates = [
  96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000,
  11_025, 8000, 7350,
]
