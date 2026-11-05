//// Search is separate Standard inference and may fall through to another
//// provider; this wire boundary must never imply Blue session protections.

import albedo/harness/extensions/codex/search
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None}

pub fn codex_search_query_has_no_blue_access_program_test() -> Nil {
  let encoded =
    json.to_string(search.body("search-model", "literal search query"))
  let assert Ok(#("search-model", [["literal search query"]], None)) =
    json.parse(encoded, {
      use model <- decode.field("model", decode.string)
      let content = {
        use text <- decode.field("text", decode.string)
        decode.success(text)
      }
      let input = {
        use texts <- decode.field("content", decode.list(content))
        decode.success(texts)
      }
      use text <- decode.field("input", decode.list(input))
      use programs <- decode.optional_field(
        "access_programs",
        None,
        decode.optional(decode.dynamic),
      )
      decode.success(#(model, text, programs))
    })
  Nil
}
