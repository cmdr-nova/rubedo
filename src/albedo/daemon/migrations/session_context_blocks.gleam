//// Rewrites the saved prompts of sessions made before context blocks were
//// stored as names and bodies. The old rows hold rendered inputs, so this
//// reads the `<extension-context>` frame once and keeps the name and body.

import albedo/harness/sdk/context_block.{type ContextBlock, ContextBlock}
import albedo/harness/sdk/store
import albedo/harness/sdk/transcript_codec
import albedo/openai_api/types
import albedo/text_scalars
import gleam/dynamic/decode
import gleam/list
import gleam/result
import gleam/string
import sqlight

/// Converts each saved prompt whose context is not yet JSON. A context that
/// cannot be read stays as it is: readers ignore it, as they always have.
pub fn run(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use rows <- result.try(
        store.rows(
          db,
          "SELECT session,kind,context FROM session_prompts WHERE substr(context,1,1)!=x'5b'",
          [],
          {
            use session <- decode.field(0, decode.string)
            use kind <- decode.field(1, decode.string)
            use context <- decode.field(2, decode.bit_array)
            decode.success(#(session, kind, context))
          },
        ),
      )
      list.try_each(rows, fn(row) {
        let #(session, kind, context) = row
        case transcript_codec.unpack_list(context, fn(_) { Error(Nil) }) {
          Error(Nil) -> Ok(Nil)
          Ok(inputs) ->
            store.run(
              db,
              "UPDATE session_prompts SET context=? WHERE session=? AND kind=?",
              [
                sqlight.blob(context_block.pack(blocks(inputs))),
                sqlight.text(session),
                sqlight.text(kind),
              ],
            )
        }
      })
    })
  })
}

fn blocks(inputs: List(types.Input)) -> List(ContextBlock) {
  list.filter_map(inputs, fn(input) {
    case input {
      types.User(text) -> Ok(block(text))
      _ -> Error(Nil)
    }
  })
}

/// An extension's block read out of its frame; any other text is the
/// APPEND_SYSTEM.md text.
fn block(text: String) -> ContextBlock {
  let opening = "<extension-context name=\""
  let closing = "\n</extension-context>"
  case string.starts_with(text, opening), string.ends_with(text, closing) {
    True, True -> {
      let assert Ok(#(_, framed)) = string.split_once(text, opening)
      case string.split_once(framed, "\">\n") {
        Ok(#(name, rest)) ->
          ContextBlock(
            name,
            text_scalars.take(
              rest,
              text_scalars.length(rest) - text_scalars.length(closing),
            ),
          )
        Error(Nil) -> ContextBlock(context_block.append_system, text)
      }
    }
    _, _ -> ContextBlock(context_block.append_system, text)
  }
}
