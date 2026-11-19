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
    types.within_clip_budget(
      [
        types.UserImage("first", [clip("a"), picture()]),
        types.User("between"),
        types.ToolOutput("call", "out", [clip("b"), clip("c")]),
      ],
      types.any_images,
    )
  assert output == "out"
  assert list.length(kept) == 2
  assert first
    == "first\n[1 clip(s) omitted: newer clips fill this request's media budget]"
  assert first_images == [picture()]
}

pub fn a_message_left_without_images_is_text_test() -> Nil {
  let assert [types.User(text), _, _] =
    types.within_clip_budget(
      [
        types.UserImage("old", [clip("a")]),
        types.UserImage("new", [clip("b")]),
        types.UserImage("newest", [clip("c")]),
      ],
      types.any_images,
    )
  assert text
    == "old\n[1 clip(s) omitted: newer clips fill this request's media budget]"
}

pub fn a_smaller_wire_budget_keeps_fewer_clips_test() -> Nil {
  let limits =
    types.ImageLimits(
      ..types.any_images,
      clip_budget: types.max_clip_encoded_bytes,
    )
  let assert [types.User(old), types.User(_), types.UserImage(_, [_])] =
    types.within_clip_budget(
      [
        types.UserImage("old", [clip("a")]),
        types.UserImage("new", [clip("b")]),
        types.UserImage("newest", [clip("c")]),
      ],
      limits,
    )
  assert old
    == "old\n[1 clip(s) omitted: newer clips fill this request's media budget]"
}

pub fn a_clip_past_the_wires_cap_is_left_out_test() -> Nil {
  let limits = types.ImageLimits(..types.any_images, max_clip_bytes: 20_000_000)
  let assert [types.UserImage(text, [kept])] =
    types.within_clip_budget(
      [types.UserImage("both", [clip("a"), picture()])],
      limits,
    )
  assert kept == picture()
  assert text
    == "both\n[1 clip(s) omitted: this model takes clips of at most 19.1 MiB]"
  assert types.media_refusal(
      types.ImageLimits(..limits, media: ["audio/wav"]),
      clip("a"),
    )
    == Some("this model takes clips of at most 19.1 MiB, not 20 MiB")
}

pub fn clips_that_fill_the_budget_exactly_fit_test() -> Nil {
  let budget = 12_582_912
  assert types.clip_budget_refusal(budget, budget - 10, 10) == None
  assert types.clip_budget_refusal(budget, budget + 5, 0) == None
  let assert Some(reason) = types.clip_budget_refusal(budget, budget - 10, 11)
  assert reason
    == "these clips take 0 MiB, and the session's clips already hold 12 MiB of the 12 MiB one request carries"
  let assert Some(reason) =
    types.clip_budget_refusal(
      types.request_clip_budget,
      40 * 1_048_576,
      types.max_clip_encoded_bytes,
    )
  assert reason
    == "these clips take 26.7 MiB, and the session's clips already hold 40 MiB of the 64 MiB one request carries"
}
