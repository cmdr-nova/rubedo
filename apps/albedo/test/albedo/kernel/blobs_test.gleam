//// e2e cannot make a restart lose chosen parts, so these feed them one at a time

import albedo/kernel as python
import albedo/kernel/blobs
import albedo/kernel/frame as kernel_frame
import albedo/kernel/wire
import albedo_model as types
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/string

fn part(
  id: String,
  digest: String,
  index: Int,
  parts: Int,
  data: BitArray,
) -> Dynamic {
  let envelope =
    json.object([
      #("seq", json.int(index + 1)),
      #("ack", json.int(0)),
      #(
        "frame",
        json.object([
          #("type", json.string("blob")),
          #("id", json.string(id)),
          #("digest", json.string(digest)),
          #("part", json.int(index)),
          #("parts", json.int(parts)),
        ]),
      ),
    ])
    |> json.to_string
    |> bit_array.from_string
  let size = bit_array.byte_size(envelope)
  let assert wire.Framed(frame:, ..) =
    wire.decode(<<0, size:size(32), envelope:bits, data:bits>>)
  frame
}

fn done(id: String, images: List(json.Json)) -> kernel_frame.Frame {
  let assert Ok(body) =
    json.object([
      #("type", json.string("done")),
      #("id", json.string(id)),
      #("status", json.string("ok")),
      #("output", json.string("")),
      #("value", json.string("")),
      #("truncated", json.bool(False)),
      #("images", json.preprocessed_array(images)),
    ])
    |> json.to_string
    |> json.parse(decode.dynamic)
  kernel_frame.read(body)
}

fn clip(digest: String) -> json.Json {
  json.object([#("clip", json.string(digest))])
}

fn images(received: kernel_frame.Frame) -> List(String) {
  let assert Ok(entries) =
    decode.run(received.body, decode.at(["images"], decode.list(decode.string)))
  entries
}

pub fn parts_in_order_put_the_whole_clip_in_its_place_test() -> Nil {
  let held =
    blobs.new()
    |> blobs.add(part("c1", "d1", 0, 2, <<"RIFF":utf8>>))
    |> blobs.add(part("c1", "d1", 1, 2, <<"WAVE":utf8>>))
  let #(resolved, held) =
    blobs.resolve(held, done("c1", [clip("d1"), json.string("cGljdHVyZQ==")]))
  assert images(resolved)
    == [bit_array.base64_encode(<<"RIFFWAVE":utf8>>, True), "cGljdHVyZQ=="]
  assert blobs.size(held) == 0
}

pub fn a_clip_missing_its_first_parts_is_an_image_error_test() -> Nil {
  // d1's part 0 was acked before a restart, so the kernel never resends it
  let held =
    blobs.new()
    |> blobs.add(part("c1", "d1", 1, 2, <<"WAVE":utf8>>))
    |> blobs.add(part("c1", "d2", 0, 2, <<"RIFF":utf8>>))
  assert blobs.size(held) == 4
  let #(resolved, _) = blobs.resolve(held, done("c1", [clip("d1"), clip("d2")]))
  let assert Ok(outcome) = decode.run(resolved.body, python.outcome_decoder())
  assert outcome.images == []
  let assert [first, second] = outcome.image_errors
  assert string.starts_with(
    first,
    "image 1: clip d1 did not reach albedo whole",
  )
  assert string.starts_with(
    second,
    "image 2: clip d2 did not reach albedo whole",
  )
}

pub fn a_finished_cell_drops_the_parts_it_left_test() -> Nil {
  let held = blobs.new() |> blobs.add(part("c1", "d1", 0, 2, <<1, 2, 3>>))
  assert blobs.size(held) == 3
  let #(_, held) = blobs.resolve(held, done("c1", []))
  assert blobs.size(held) == 0
}

pub fn held_parts_stay_within_the_outbox_bound_test() -> Nil {
  let chunk = <<0:size(33_554_432)>>
  let held =
    list.repeat(Nil, 17)
    |> list.index_fold(blobs.new(), fn(held, _, index) {
      blobs.add(held, part("c1", "d" <> int.to_string(index), 0, 2, chunk))
    })
  assert blobs.size(held) <= 67_108_864
  let held = blobs.add(held, part("c1", "d16", 1, 2, chunk))
  let #(resolved, _) =
    blobs.resolve(held, done("c1", [clip("d16"), clip("d0")]))
  let assert Ok(outcome) = decode.run(resolved.body, python.outcome_decoder())
  let assert [newest, oldest] = outcome.image_errors
  assert !string.contains(newest, "did not reach")
  assert string.contains(oldest, "clip d0 did not reach albedo whole")
}

pub fn a_video_keeps_the_fps_it_was_shown_at_test() -> Nil {
  let webm = <<
    0x1a, 0x45, 0xdf, 0xa3, 0x87, 0x42, 0x82, 0x84, "webm":utf8, 0x18, 0x53,
    0x80, 0x67, 0x83, 0xec, 0x81, 0x00,
  >>
  let held =
    blobs.new()
    |> blobs.add(part("c1", "d1", 0, 1, webm))
  let shown =
    json.object([#("clip", json.string("d1")), #("fps", json.float(5.0))])
  let inline = fn(data, fps) {
    json.object([
      #("data", json.string(bit_array.base64_encode(data, True))),
      #("fps", fps),
    ])
  }
  let wav = <<
    "RIFF":utf8, 44:little-size(32), "WAVEfmt ":utf8, 16:little-size(32),
    1:little-size(16), 1:little-size(16), 8000:little-size(32),
    16_000:little-size(32), 2:little-size(16), 16:little-size(16), "data":utf8,
    8:little-size(32), 0:size(64),
  >>
  let #(resolved, _) =
    blobs.resolve(
      held,
      done("c1", [
        shown,
        inline(webm, json.int(2)),
        inline(wav, json.float(1.0)),
        inline(webm, json.string("fast")),
      ]),
    )
  let assert Ok(outcome) = decode.run(resolved.body, python.outcome_decoder())
  let assert [first, second] = outcome.images
  assert types.clip_fps(first) == Some(5.0)
  assert types.clip_fps(second) == Some(2.0)
  assert outcome.image_errors
    == ["image 3: only a video takes fps", "image 4: fps must be a number"]
}
