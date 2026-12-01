//// a sticker-only message still needs text the model can read.

import albedo_ext_discord/ingest
import albedo_ext_discord/media_refs
import gleam/json
import gleam/option.{None, Some}
import gleam/string

pub fn recall_question_strips_the_bots_own_mentions_test() -> Nil {
  let bot = Some("900000000000000001")
  assert ingest.recall_question("!recall question", bot) == Some("question")
  assert ingest.recall_question("<@900000000000000001> !recall q", bot)
    == Some("q")
  assert ingest.recall_question("<@!900000000000000001> !recall q", bot)
    == Some("q")
  assert ingest.recall_question("<@albedo-bot:900000000000000001> !recall", bot)
    == Some("")
  assert ingest.recall_question(
      "<@albedo-bot:900000000000000001> !recall named question",
      bot,
    )
    == Some("named question")
}

pub fn recall_question_ignores_other_and_bare_mentions_test() -> Nil {
  let bot = Some("900000000000000001")
  assert ingest.recall_question(
      "<@neighbor:900000000000000033> !recall foreign question",
      bot,
    )
    == None
  assert ingest.recall_question("<@&900000000000000001> !recall q", bot) == None
  assert ingest.recall_question("<@&Mod:900000000000000001> !recall q", bot)
    == None
  assert ingest.recall_question("hello !recall q", bot) == None
  assert ingest.recall_question(
      "<@albedo-bot:900000000000000001> !recall",
      None,
    )
    == None
}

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
