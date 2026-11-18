//// Clips past a request's clip budget are refused where they arrive; a
//// history already past it, after a model switch, is sent newest first
//// within it.

import albedo_model as types
import gleam/list
import gleam/option.{None, Some}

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

pub fn older_clips_past_the_budget_become_a_note_test() -> Nil {
  let assert [
    types.UserImage(first, first_images),
    types.User(_),
    types.ToolOutput(_, output, kept),
  ] =
    types.within_clip_budget([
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
    types.within_clip_budget([
      types.UserImage("old", [clip("a")]),
      types.UserImage("new", [clip("b")]),
      types.UserImage("newest", [clip("c")]),
    ])
  assert text
    == "old\n[1 clip(s) omitted: newer clips fill this request's media budget]"
}

pub fn clips_that_fill_the_budget_exactly_fit_test() -> Nil {
  assert types.clip_budget_refusal(types.request_clip_budget - 10, 10) == None
  assert types.clip_budget_refusal(types.request_clip_budget + 5, 0) == None
  let assert Some(reason) =
    types.clip_budget_refusal(types.request_clip_budget - 10, 11)
  assert reason
    == "these clips take 0 MiB, and the session's clips already hold 64 MiB of the 64 MiB one request carries"
  let assert Some(reason) =
    types.clip_budget_refusal(40 * 1_048_576, types.max_clip_encoded_bytes)
  assert reason
    == "these clips take 26.7 MiB, and the session's clips already hold 40 MiB of the 64 MiB one request carries"
}
