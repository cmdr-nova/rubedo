//// What each model takes in of a clip: the copies it is sent instead of a
//// long clip, the fastest rate it samples a video at, and the tokens a
//// second of audio and a video frame cost. They are the `media` section of
//// `model_facts`, which owns the layers, merging, and matching. The wire
//// keeps the clip types it carries and whether it can send a frame rate.

import albedo_model as types
import albedo_sdk/model_facts
import gleam/dynamic/decode
import gleam/int
import gleam/option.{None, Some}

pub type Entry {
  Entry(
    id: String,
    layer: String,
    match: model_facts.Match,
    fidelity: types.Fidelity,
  )
}

pub fn table() -> model_facts.Table(Entry) {
  model_facts.section("media", entry_decoder())
}

/// The fidelity of the first matching entry, without its frame-rate bound
/// when the wire cannot send a rate. A model no entry matches is sent its
/// clips whole and priced by their size.
pub fn fidelity(
  extension: String,
  endpoint: String,
  model: String,
  frame_rate: Bool,
) -> types.Fidelity {
  model_facts.refresh()
  let found =
    model_facts.first(
      table().entries,
      fn(entry) { entry.match },
      extension,
      model_facts.host(endpoint),
      model,
    )
  case found, frame_rate {
    None, _ -> types.full_fidelity
    Some(entry), True -> entry.fidelity
    Some(entry), False -> types.Fidelity(..entry.fidelity, max_fps: None)
  }
}

pub fn entry_decoder() -> decode.Decoder(Entry) {
  use id <- decode.field("id", decode.string)
  use layer <- decode.field("layer", decode.string)
  use match <- decode.optional_field(
    "match",
    model_facts.anything,
    model_facts.match_decoder(),
  )
  use fidelity <- decode.field("media", fidelity_decoder())
  decode.success(Entry(id, layer, match, fidelity))
}

fn fidelity_decoder() -> decode.Decoder(types.Fidelity) {
  use audio <- decode.optional_field(
    "audio",
    None,
    decode.optional(audio_decoder()),
  )
  use video <- decode.optional_field(
    "video",
    None,
    decode.optional(video_decoder()),
  )
  use max_fps <- decode.optional_field("maxFps", None, decode.optional(rate()))
  use tokens <- decode.optional_field(
    "tokens",
    None,
    decode.optional(tokens_decoder()),
  )
  decode.success(types.Fidelity(audio, video, max_fps, tokens))
}

fn audio_decoder() -> decode.Decoder(types.AudioCopy) {
  use sources <- decode.optional_field(
    "sources",
    [],
    decode.list(decode.string),
  )
  use rate <- decode.field(
    "rate",
    model_facts.positive("a sample rate in hertz"),
  )
  use kbps <- decode.field("kbps", model_facts.positive("a bitrate in kbps"))
  decode.success(types.AudioCopy(sources, rate, kbps))
}

fn video_decoder() -> decode.Decoder(types.VideoCopy) {
  use edge <- decode.field("edge", model_facts.positive("an edge in pixels"))
  use fps <- decode.field("fps", rate())
  use audio <- decode.field("audio", audio_decoder())
  decode.success(types.VideoCopy(edge, fps, audio))
}

fn tokens_decoder() -> decode.Decoder(types.ClipTokens) {
  use audio <- decode.field(
    "audioSecond",
    model_facts.positive("a token count"),
  )
  use frame <- decode.field("frame", model_facts.positive("a token count"))
  decode.success(types.ClipTokens(audio:, frame:))
}

/// Frames a second, above 0.
fn rate() -> decode.Decoder(Float) {
  decode.one_of(decode.float, or: [decode.map(decode.int, int.to_float)])
  |> decode.then(fn(value) {
    case value >. 0.0 {
      True -> decode.success(value)
      False -> decode.failure(0.0, "frames a second above 0")
    }
  })
}
