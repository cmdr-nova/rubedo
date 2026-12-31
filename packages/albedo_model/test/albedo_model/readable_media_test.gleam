//// What a request carries of a row's media for a model that reads only some
//// kinds: every picture unless the model reads text only, every clip whose
//// type the model reads, in their order, and a note in place of the rest.
//// The transcript keeps the row as it was, so a model switch back sends it
//// whole again. Clips the model cannot read are refused where they arrive.
////
//// Defects: a clip sent to a model or wire that refuses it (which fails
//// every later request), a picture sent to a text-only model, a dropped
//// item left unnamed, a readable one dropped or reordered, and filtering
//// that changes a row already filtered.

import albedo_model as types
import albedo_property
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck

const clip_types = ["audio/wav", "audio/mpeg", "video/webm", "video/mp4"]

fn pick(values: List(a)) -> qcheck.Generator(a) {
  let assert [first, ..rest] = list.map(values, qcheck.return)
  qcheck.from_generators(first, rest)
}

fn image(mime: String, label: String) -> types.Image {
  let #(width, height) = case string.starts_with(mime, "image/") {
    True -> #(8, 8)
    False -> #(0, 0)
  }
  let assert Ok(image) =
    types.stored_image(
      mime,
      label,
      1024,
      fn() { Error(Nil) },
      width,
      height,
      700,
    )
  image
}

fn picture_or_clip() -> qcheck.Generator(String) {
  pick(["image/png", ..clip_types])
}

type Case {
  Case(
    mimes: List(String),
    reads: List(String),
    text_only: Bool,
    tool_output: Bool,
  )
}

fn case_generator() -> qcheck.Generator(Case) {
  use mimes <- qcheck.bind(qcheck.generic_list(
    picture_or_clip(),
    qcheck.bounded_int(0, 5),
  ))
  use reads <- qcheck.bind(qcheck.generic_list(
    pick(clip_types),
    qcheck.bounded_int(0, 4),
  ))
  use text_only <- qcheck.bind(qcheck.bool())
  use tool_output <- qcheck.map(qcheck.bool())
  Case(mimes:, reads: list.unique(reads), text_only:, tool_output:)
}

fn readable(limits: types.ImageLimits, mime: String) -> Bool {
  case string.starts_with(mime, "image/") {
    True -> limits.max_images != Some(0)
    False -> list.contains(limits.media, mime)
  }
}

/// The text and media a request carries for `input`.
fn carried(input: types.Input) -> #(String, List(types.Image)) {
  case input {
    types.UserImage(text, images) -> #(text, images)
    types.ToolOutput(_, output, images) -> #(output, images)
    types.User(text) -> #(text, [])
    _ -> panic as "a media row became another kind of input"
  }
}

pub fn a_request_carries_only_the_media_its_model_reads_test() -> Nil {
  use Case(mimes:, reads:, text_only:, tool_output:) <- albedo_property.run(
    300,
    case_generator(),
  )
  let limits =
    types.ImageLimits(
      ..types.any_images,
      media: reads,
      max_images: case text_only {
        True -> Some(0)
        False -> None
      },
    )
  let images =
    list.index_map(mimes, fn(mime, at) { image(mime, int.to_string(at)) })
  let input = case tool_output {
    True -> types.ToolOutput("call", "ran", images)
    False -> types.UserImage("said", images)
  }
  let filtered = types.readable_input(limits, input)
  let #(original, _) = carried(input)
  let #(text, kept) = carried(filtered)
  let expected =
    list.zip(mimes, images)
    |> list.filter(fn(pair) { readable(limits, pair.0) })
    |> list.map(fn(pair) { pair.1 })
  assert kept == expected
  // A dropped item is named in a note after the row's own text.
  assert string.starts_with(text, original)
  assert { text == original } == { list.length(kept) == list.length(images) }
  // Filtering what was already filtered changes nothing.
  assert types.readable_input(limits, filtered) == filtered
  assert_clip_refusals(limits, mimes, images)
}

/// A session can change models after a clip was heard. The note describes the
/// model reading it now, not what happened when the clip arrived.
pub fn a_dropped_clip_may_have_reached_an_earlier_model_test() -> Nil {
  let heard = types.ToolOutput("call", "ran", [image("audio/wav", "a")])
  let hears = types.ImageLimits(..types.any_images, media: ["audio/wav"])
  let deaf = types.ImageLimits(..types.any_images, media: [])
  assert types.readable_input(hears, heard) == heard
  let #(text, kept) = carried(types.readable_input(deaf, heard))
  assert kept == []
  assert text
    == "ran\n[1 clip(s) omitted: this model does not read audio/wav; an earlier model in this session may have]"
}

fn assert_clip_refusals(
  limits: types.ImageLimits,
  mimes: List(String),
  images: List(types.Image),
) -> Nil {
  // A clip the model cannot read is refused where it arrives.
  list.zip(mimes, images)
  |> list.each(fn(pair) {
    case string.starts_with(pair.0, "image/") {
      True -> Nil
      False -> {
        assert { types.media_refusal(limits, pair.1) == None }
          == list.contains(limits.media, pair.0)
      }
    }
  })
}
