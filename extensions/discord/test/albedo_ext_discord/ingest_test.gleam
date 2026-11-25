//// a sticker-only message still needs text the model can read.

import albedo_ext_discord/ingest
import albedo_ext_discord/media_refs
import gleam/json
import gleam/option.{None, Some}
import gleam/string

pub fn sticker_items_decode_and_render_test() -> Nil {
  let payload =
    "{\"id\":\"1\",\"channel_id\":\"2\",\"content\":\"\","
    <> "\"author\":{\"id\":\"3\",\"username\":\"alice\"},"
    <> "\"sticker_items\":[{\"id\":\"900\",\"name\":\"party parrot\",\"format_type\":4}]}"
  let assert Ok(message) = json.parse(payload, ingest.decoder())
  assert message.sticker_items == [ingest.StickerItem("900", "party parrot", 4)]
  assert ingest.excerpt(message) == Some("[sticker: party parrot]")
  assert string.ends_with(
    ingest.body(message, media_refs.Location("bot", 1, 1), None),
    "sticker: party parrot",
  )
}
