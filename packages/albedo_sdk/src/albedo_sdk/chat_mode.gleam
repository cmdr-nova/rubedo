//// Rubedo: chat-only models, the `chat` section of `model_facts`. A request
//// to a matched model carries the session's persona or base instructions and
//// the conversation, with no tool definitions, tool instructions or
//// extension context. It is meant for small local models that cannot drive
//// the python tool and read every prompt token on a CPU, such as a public
//// companion persona served by Ollama.
////
//// An entry matches on `host` and `model`; an entry that names an
//// `extension` never matches, since the request path knows the endpoint and
//// model but not which extension serves them.

import albedo_sdk/model_facts
import gleam/dynamic/decode
import gleam/option

pub type Entry {
  Entry(
    id: String,
    layer: String,
    match: model_facts.Match,
    tools: Bool,
    note: String,
  )
}

fn table() -> model_facts.Table(Entry) {
  model_facts.section("chat", entry_decoder())
}

/// Whether requests to `model` at `endpoint` leave the tools out.
pub fn tools_off(endpoint: String, model: String) -> Bool {
  case
    model_facts.first(
      table().entries,
      fn(entry) { entry.match },
      "",
      model_facts.host(endpoint),
      model,
    )
  {
    option.Some(Entry(tools: False, ..)) -> True
    _ -> False
  }
}

pub fn entry_decoder() -> decode.Decoder(Entry) {
  use id <- decode.field("id", decode.string)
  use layer <- decode.field("layer", decode.string)
  use match <- decode.optional_field(
    "match",
    model_facts.anything,
    model_facts.match_decoder(),
  )
  use tools <- decode.subfield(["chat", "tools"], decode.bool)
  use note <- decode.optional_field("note", "", decode.string)
  decode.success(Entry(id, layer, match, tools, note))
}
