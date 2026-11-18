//// A history of clips is sent newest first within the request's clip
//// budget, so a long session's request never outgrows what a provider takes.

import albedo_model as types
import gleam/list
import gleam/option

fn clip(hash: String) -> types.Image {
  let assert Ok(image) =
    types.stored_image(
      "audio/wav",
      hash,
      types.max_clip_encoded_bytes,
      fn() { Error(Nil) },
      0,
      0,
      types.max_clip_bytes,
    )
  image
}

fn picture() -> types.Image {
  let assert Ok(image) =
    types.stored_image("image/png", "p", 1024, fn() { Error(Nil) }, 8, 8, 700)
  image
}

const limits =
  types.ImageLimits(
    types.max_image_edge,
    option.None,
    types.gemini_vision,
    types.gemini_clips,
  )

pub fn older_clips_past_the_budget_become_a_note_test() -> Nil {
  let assert [
    types.UserImage(first, first_images),
    types.User(_),
    types.ToolOutput(_, output, kept),
  ] =
    types.readable_request(limits, [
      types.UserImage("first", [clip("a"), picture()]),
      types.User("between"),
      types.ToolOutput("call", "out", [clip("b"), clip("c")]),
    ])
  assert output == "out"
  assert list.length(kept) == 2
  assert first
    == "first\n[1 clip(s) omitted: newer clips fill this request's media budget]"
  assert first_images == [picture()]
}

pub fn a_message_left_without_images_is_text_test() -> Nil {
  let assert [types.User(text), _, _] =
    types.readable_request(limits, [
      types.UserImage("old", [clip("a")]),
      types.UserImage("new", [clip("b")]),
      types.UserImage("newest", [clip("c")]),
    ])
  assert text
    == "old\n[1 clip(s) omitted: newer clips fill this request's media budget]"
}
