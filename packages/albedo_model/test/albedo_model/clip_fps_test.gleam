import albedo_model as types
import gleam/option.{None, Some}

fn video() -> types.Image {
  let assert Ok(image) =
    types.stored_image("video/webm", "v", 8, fn() { Error(Nil) }, 0, 0, 6)
  image
}

fn limits(max_fps: option.Option(Float)) -> types.ImageLimits {
  types.ImageLimits(
    ..types.any_images,
    media: types.gemini_clips,
    fidelity: types.Fidelity(..types.gemini_fidelity, max_fps:),
  )
}

pub fn only_a_video_takes_a_rate_above_zero_test() -> Nil {
  let assert Ok(sampled) = types.with_fps(video(), Some(0.5))
  assert types.clip_fps(sampled) == Some(0.5)
  assert types.image_meta(sampled) == types.image_meta(video())
  let assert Ok(plain) = types.with_fps(sampled, None)
  assert plain == video()
  let assert Error(_) = types.with_fps(video(), Some(0.0))
  let assert Ok(audio) =
    types.stored_image("audio/wav", "a", 8, fn() { Error(Nil) }, 0, 0, 6)
  let assert Error(_) = types.with_fps(audio, Some(1.0))
  Nil
}

pub fn a_rate_the_model_cannot_take_is_refused_test() -> Nil {
  let assert Ok(sampled) = types.with_fps(video(), Some(10.0))
  assert types.media_refusal(limits(Some(24.0)), sampled) == None
  assert types.media_refusal(limits(Some(8.0)), sampled)
    == Some("this model samples a video at 8 fps at most, not 10")
  assert types.media_refusal(limits(None), sampled)
    == Some("this model takes no fps for a video")
  assert types.media_refusal(limits(None), video()) == None
}

pub fn a_stored_rate_is_capped_or_dropped_with_a_note_test() -> Nil {
  let assert Ok(sampled) = types.with_fps(video(), Some(20.0))
  let input = types.ToolOutput("call", "out", [sampled])

  assert types.readable_input(limits(Some(24.0)), input) == input

  let assert types.ToolOutput(_, capped_note, [capped]) =
    types.readable_input(limits(Some(10.0)), input)
  assert types.clip_fps(capped) == Some(10.0)
  assert capped_note
    == "out\n[1 video sent at 10 fps, this model's most; asked for 20]"

  let assert types.ToolOutput(_, dropped_note, [dropped]) =
    types.readable_input(limits(None), input)
  assert dropped == video()
  assert dropped_note
    == "out\n[1 video sent without its 20 fps: this model samples at its own rate]"
}

pub fn a_clip_costs_its_seconds_at_the_wire_rate_test() -> Nil {
  let assert Ok(audio) =
    types.stored_image("audio/wav", "a", 8, fn() { Error(Nil) }, 0, 0, 6)
  let assert Ok(sampled) = types.with_fps(video(), Some(5.0))
  let gemini = types.gemini_fidelity
  assert types.clip_tokens(gemini, audio, 1500) == Some(48)
  // one frame a second, and the part of a second left over gets one too
  assert types.clip_tokens(gemini, video(), 1500) == Some(48 + 2 * 70)
  assert types.clip_tokens(gemini, sampled, 1500) == Some(48 + 8 * 70)
  assert types.clip_tokens(types.chat_fidelity, audio, 1500) == None
  assert types.clip_tokens(types.full_fidelity, video(), 1500) == None
}
