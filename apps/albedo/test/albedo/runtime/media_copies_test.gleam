import albedo/history/conversation
import albedo/runtime
import albedo/runtime/media_copies
import albedo_env
import albedo_file
import albedo_model as types
import albedo_sdk/image
import albedo_sdk/store
import gleam/bit_array
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/string
import sqlight

@external(erlang, "albedo_runtime_test_support", "temporary_database")
fn temporary_database() -> String

@external(erlang, "albedo_runtime_test_support", "cleanup")
fn cleanup(path: String) -> Nil

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> a

/// the sleep holds the first encode open for the second request
const ffmpeg =
  "#!/bin/sh
tools=$(dirname \"$0\")
echo run >> \"$tools/calls\"
sleep 1
for out; do :; done
cp \"$tools/encoded.mp3\" \"$out\"
"

const stopped_ffmpeg =
  "#!/bin/sh
tools=$(dirname \"$0\")
echo run >> \"$tools/calls\"
[ -f \"$tools/die\" ] && kill -9 $$
for out; do :; done
cp \"$tools/encoded.mp3\" \"$out\"
"

const heard = "[1 clip(s) sent re-encoded as 16 kHz mono MP3]"

/// the sleep makes the encodes overlap, or the peak count proves nothing
const counting_ffmpeg =
  "#!/bin/sh
tools=$(dirname \"$0\")
touch \"$tools/running.$$\"
ls \"$tools\" | grep -c '^running\\.' >> \"$tools/peaks\"
sleep 1
rm \"$tools/running.$$\"
for out; do :; done
cp \"$tools/encoded.mp3\" \"$out\"
"

pub fn requests_wanting_one_copy_encode_it_once_test() -> Nil {
  use ledger, tools <- with_ffmpeg(ffmpeg)
  let sent = process.new_subject()
  list.each([1, 2], fn(_) {
    process.spawn(fn() { process.send(sent, hear(ledger)) })
  })
  let assert Ok(first) = process.receive(sent, 10_000)
  let assert Ok(second) = process.receive(sent, 10_000)

  let assert [types.UserImage(text, [copy])] = first
  assert first == second
  assert string.ends_with(text, heard)
  assert types.image_meta(copy).0 == "audio/mpeg"
  assert calls(tools) == 1
}

pub fn an_encode_cut_short_is_tried_again_later_test() -> Nil {
  use ledger, tools <- with_ffmpeg(stopped_ffmpeg)
  let assert Ok(Nil) = albedo_file.write_private(tools <> "/die", <<>>)
  let assert [types.UserImage("hear", [original])] = hear(ledger)
  assert types.image_meta(original).0 == "audio/wav"
  let assert [types.UserImage("hear", _)] = hear(ledger)
  assert calls(tools) == 1

  albedo_file.delete(tools <> "/die")
  let assert Ok(Nil) =
    store.write(
      ledger,
      "UPDATE image_copies SET retry_at=0 WHERE retry_at IS NOT NULL",
      [],
    )
  let assert [types.UserImage(text, [copy])] = hear(ledger)
  assert string.ends_with(text, heard)
  assert types.image_meta(copy).0 == "audio/mpeg"
  assert calls(tools) == 2
}

pub fn encodes_take_turns_past_a_bound_test() -> Nil {
  use ledger, tools <- with_ffmpeg(counting_ffmpeg)
  let sent = process.new_subject()
  list.each(lengths, fn(samples) {
    process.spawn(fn() { process.send(sent, hear_clip(ledger, samples)) })
  })
  list.each(lengths, fn(_) {
    let assert Ok([types.UserImage(text, _)]) = process.receive(sent, 20_000)
    assert string.ends_with(text, heard)
  })
  let assert Ok(peaks) = albedo_file.read(tools <> "/peaks")
  let assert Ok(peaks) = bit_array.to_string(peaks)
  let peaks =
    string.split(string.trim(peaks), "\n")
    |> list.filter_map(fn(line) { int.parse(string.trim(line)) })
  assert list.length(peaks) == 4
  assert list.all(peaks, fn(peak) { peak <= 2 })
}

fn with_ffmpeg(script: String, body: fn(store.Store, String) -> Nil) -> Nil {
  let path = temporary_database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  // copies reference their source image, so the sources are stored first
  list.each(lengths, fn(samples) {
    let assert Ok(Nil) =
      store.write(ledger, "INSERT INTO images(hash,data) VALUES(?,?)", [
        sqlight.text(types.image_identity(clip(samples))),
        sqlight.blob(wav(samples)),
      ])
  })
  let tools = path <> "-tools"
  albedo_file.ensure_parent(tools <> "/ffmpeg")
  let assert Ok(Nil) =
    albedo_file.write_private(tools <> "/ffmpeg", <<script:utf8>>)
  let _ = change_mode(tools <> "/ffmpeg", 0o755)
  let assert Ok(Nil) =
    albedo_file.write_private(tools <> "/encoded.mp3", mp3(3))
  let previous = albedo_env.get("PATH")
  albedo_env.set("PATH", tools <> ":" <> previous)
  body(ledger, tools)
  albedo_env.set("PATH", previous)
  cleanup(path)
}

/// over media_copies' `smallest`, or the clip is never encoded
fn hear(ledger: store.Store) -> List(types.Input) {
  hear_clip(ledger, 200_000)
}

fn hear_clip(ledger: store.Store, samples: Int) -> List(types.Input) {
  let limits =
    types.ImageLimits(
      ..types.any_images,
      media: types.gemini_clips,
      fidelity: types.Fidelity(
        ..types.full_fidelity,
        audio: Some(types.AudioCopy(["audio/wav"], 16_000, 32)),
      ),
    )
  media_copies.apply(ledger, limits, [types.UserImage("hear", [clip(samples)])])
}

/// a sample apart, so each one hashes to its own clip
const lengths = [200_000, 200_001, 200_002, 200_003]

fn clip(samples: Int) -> types.Image {
  let assert Ok(clip) =
    image.media_from_base64(bit_array.base64_encode(wav(samples), True))
  clip
}

fn calls(tools: String) -> Int {
  let assert Ok(calls) = albedo_file.read(tools <> "/calls")
  let assert Ok(calls) = bit_array.to_string(calls)
  list.length(string.split(calls, "\n")) - 1
}

fn mp3(frames: Int) -> BitArray {
  list.repeat(<<0xff, 0xfb, 0x90, 0x64, 0:size(3304)>>, frames)
  |> bit_array.concat
}

fn wav(samples: Int) -> BitArray {
  let data = 2 * samples
  <<
    "RIFF":utf8,
    { 36 + data }:little-size(32),
    "WAVEfmt ":utf8,
    16:little-size(32),
    1:little-size(16),
    1:little-size(16),
    8000:little-size(32),
    16_000:little-size(32),
    2:little-size(16),
    16:little-size(16),
    "data":utf8,
    data:little-size(32),
    0:size({ data * 8 }),
  >>
}
