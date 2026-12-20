//// What each model takes in of a clip: the copies it is sent instead of a
//// long clip, the fastest rate it samples a video at, and the tokens a
//// second of audio and a video frame cost; and how many pictures one request
//// may carry. They are the `media` section of `model_facts`, which owns the
//// layers, merging, and matching. The wire keeps the clip types it carries
//// and whether it can send a frame rate.

import albedo_model as types
import albedo_sdk/model_facts
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}

pub type Entry {
  Entry(
    id: String,
    layer: String,
    match: model_facts.Match,
    fidelity: Option(types.Fidelity),
    max_images: Option(Int),
  )
}

pub type Facts {
  Facts(fidelity: types.Fidelity, max_images: Option(Int))
}

fn table() -> model_facts.Table(Entry) {
  model_facts.section("media", entry_decoder())
}

/// The fidelity of the first matching entry that states one, without its
/// frame-rate bound when the wire cannot send a rate, and the picture count
/// of the first that states `maxImages`. An entry that states only the count
/// leaves fidelity to the entries below it. A model no entry matches is sent
/// its clips whole, priced by their size, and held to the wire's count.
pub fn lookup(
  extension: String,
  endpoint: String,
  model: String,
  frame_rate: Bool,
) -> Facts {
  model_facts.refresh()
  facts(table().entries, extension, endpoint, model, frame_rate)
}

pub fn facts(
  entries: List(Entry),
  extension: String,
  endpoint: String,
  model: String,
  frame_rate: Bool,
) -> Facts {
  let matching =
    model_facts.matching(
      entries,
      fn(entry) { entry.match },
      extension,
      model_facts.host(endpoint),
      model,
    )
  let found =
    list.find_map(matching, fn(entry) { option.to_result(entry.fidelity, Nil) })
  let fidelity = case found, frame_rate {
    Error(Nil), _ -> types.full_fidelity
    Ok(fidelity), True -> fidelity
    Ok(fidelity), False -> types.Fidelity(..fidelity, max_fps: None)
  }
  let max_images =
    list.find_map(matching, fn(entry) {
      option.to_result(entry.max_images, Nil)
    })
    |> option.from_result
  Facts(fidelity:, max_images:)
}

pub fn entry_decoder() -> decode.Decoder(Entry) {
  use id <- decode.field("id", decode.string)
  use layer <- decode.field("layer", decode.string)
  use match <- decode.optional_field(
    "match",
    model_facts.anything,
    model_facts.match_decoder(),
  )
  use #(fidelity, max_images) <- decode.field("media", media_decoder())
  decode.success(Entry(id, layer, match, fidelity, max_images))
}

/// a section holding only `maxImages` states no fidelity.
fn media_decoder() -> decode.Decoder(#(Option(types.Fidelity), Option(Int))) {
  use fidelity <- decode.then(fidelity_decoder())
  use max_images <- decode.optional_field(
    "maxImages",
    None,
    decode.optional(model_facts.positive("a picture count")),
  )
  case max_images, fidelity == types.full_fidelity {
    Some(_), True -> decode.success(#(None, max_images))
    _, _ -> decode.success(#(Some(fidelity), max_images))
  }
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
