import albedo/session
import albedo/session/turn
import albedo/storage/operations
import albedo/support/turn_harness as h
import albedo_ext_snapcompact
import albedo_model as types
import albedo_property
import gleam/bit_array
import gleam/list
import gleam/option.{None, Some}
import gleam/string

fn sample_image(tag: String) -> types.Image {
  // Valid 1x1 PNG header/shape with distinct base64 payload size (~400 bytes).
  let payload = bit_array.base64_encode(<<tag:utf8, 0:2400>>, True)
  let assert Ok(img) =
    types.image(
      "image/png",
      payload,
      1,
      1,
      bit_array.byte_size(<<tag:utf8, 0:2400>>),
    )
  img
}

fn say_image(harness: h.Harness, text: String, image: types.Image) -> Nil {
  let id = h.uuid_v7()
  let submission =
    turn.Submission(
      text,
      text,
      "harness",
      turn.Chat,
      [image],
      Some(id),
      Some(id),
      None,
      [],
      None,
    )
  let assert Ok(receipt) =
    session.admit_durable(
      harness.session,
      operations.Request(id, id, operations.Message, harness.id, None),
      submission,
    )
  assert receipt.status == operations.Accepted
  h.idle(harness, 20_000)
}

fn request_images(request: types.Request) -> Int {
  list.fold(request.input, 0, fn(acc, input) {
    case input {
      types.UserImage(_, imgs) | types.ToolOutput(_, _, imgs) ->
        acc + list.length(imgs)
      _ -> acc
    }
  })
}

fn non_title_requests(harness: h.Harness) -> List(types.Request) {
  h.requests(harness) |> list.filter(fn(r) { !h.is_title(r) })
}

pub fn context_too_long_sheds_older_images_when_compaction_keeps_them_in_tail_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let harness =
    h.start(
      [
        h.text("saw 1"),
        h.text("saw 2"),
        h.Reply(
          [],
          h.Fails(types.Refused(
            types.ContextTooLong,
            Some(400),
            "The message size (34433569 bytes) exceeds 30.000MB limit.",
          )),
        ),
        h.text("recovered after shedding"),
      ],
      [albedo_ext_snapcompact.memory(), albedo_ext_snapcompact.extension()],
    )
  say_image(harness, "first shot", sample_image("one"))
  say_image(harness, "second shot", sample_image("two"))
  say_image(harness, "third shot", sample_image("three"))
  let sent = non_title_requests(harness)
  assert list.length(sent) == 4
  let assert [_, _, refused, retried] = sent
  assert request_images(refused) == 3
  assert request_images(retried) < 3
  // Newest image survives; older ones were replaced with an omission note.
  assert request_images(retried) >= 1
  assert string.contains(string.inspect(retried.input), "omitted")
  // Durable transcript still holds all 3 images.
  let transcript_imgs =
    list.fold(h.transcript(harness), 0, fn(acc, entry) {
      case entry.input {
        types.UserImage(_, imgs) | types.ToolOutput(_, _, imgs) ->
          acc + list.length(imgs)
        _ -> acc
      }
    })
  assert transcript_imgs == 3
  h.stop(harness)
}

pub fn context_too_long_sheds_images_even_without_compaction_strategy_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let harness =
    h.start(
      [
        h.text("saw 1"),
        h.Reply(
          [],
          h.Fails(types.Refused(
            types.ContextTooLong,
            Some(400),
            "The message size (34433569 bytes) exceeds 30.000MB limit.",
          )),
        ),
        h.text("recovered without strategy"),
      ],
      [],
    )
  say_image(harness, "first shot", sample_image("one"))
  say_image(harness, "second shot", sample_image("two"))
  let sent = non_title_requests(harness)
  assert list.length(sent) == 3
  let assert [_, refused, retried] = sent
  assert request_images(refused) == 2
  assert request_images(retried) == 1
  h.stop(harness)
}

pub fn context_too_long_retries_only_once_when_shed_request_still_fails_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let overflow =
    h.Reply(
      [],
      h.Fails(types.Refused(
        types.ContextTooLong,
        Some(400),
        "The message size (34433569 bytes) exceeds 30.000MB limit.",
      )),
    )
  let harness = h.start([h.text("saw 1"), overflow, overflow], [])
  say_image(harness, "first shot", sample_image("one"))
  say_image(harness, "second shot", sample_image("two"))
  let sent = non_title_requests(harness)
  assert list.length(sent) == 3
  h.stop(harness)
}
