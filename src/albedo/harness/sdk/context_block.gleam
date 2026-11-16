//// A context block an extension supplies to a session's prompt, kept as its
//// name and body until a request renders it. A saved prompt stores the blocks
//// as JSON.

import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/result

/// The name APPEND_SYSTEM.md's text carries. It is not an extension's block,
/// so a request renders it as its body alone.
pub const append_system = "append-system"

pub type ContextBlock {
  ContextBlock(name: String, body: String)
}

/// `block` as the system prompt carries it.
pub fn render(block: ContextBlock) -> String {
  case block.name == append_system {
    True -> block.body
    False ->
      "<extension-context name=\""
      <> block.name
      <> "\">\n"
      <> block.body
      <> "\n</extension-context>"
  }
}

/// `blocks` as the bytes a saved prompt keeps.
pub fn pack(blocks: List(ContextBlock)) -> BitArray {
  json.array(blocks, fn(block) {
    json.object([
      #("name", json.string(block.name)),
      #("body", json.string(block.body)),
    ])
  })
  |> json.to_string
  |> bit_array.from_string
}

/// The blocks saved as `bytes`. Bytes in another format are an error.
pub fn unpack(bytes: BitArray) -> Result(List(ContextBlock), Nil) {
  use text <- result.try(bit_array.to_string(bytes))
  json.parse(text, decode.list(block_decoder()))
  |> result.replace_error(Nil)
}

fn block_decoder() -> decode.Decoder(ContextBlock) {
  use name <- decode.field("name", decode.string)
  use body <- decode.field("body", decode.string)
  decode.success(ContextBlock(name, body))
}
