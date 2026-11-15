//// Shared persona values and read-only catalog contract.

import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None, Some}

pub type Definition {
  Definition(
    id: String,
    revision: Int,
    name: String,
    description: String,
    workspace: String,
    model: Option(String),
    effort: Option(String),
    source: String,
    instructions: String,
    body: String,
    includes: List(String),
    archived: Bool,
  )
}

pub type Metadata {
  Metadata(
    id: String,
    revision: Int,
    name: String,
    description: String,
    workspace: String,
    model: Option(String),
    effort: Option(String),
    source: String,
  )
}

pub type Error {
  Invalid(String)
  NotFound
  Storage(String)
}

pub fn metadata(d: Definition) -> Metadata {
  Metadata(
    d.id,
    d.revision,
    d.name,
    d.description,
    d.workspace,
    d.model,
    d.effort,
    d.source,
  )
}

pub fn encode_metadata(d: Metadata) -> json.Json {
  json.object([
    #("id", json.string(d.id)),
    #("revision", json.int(d.revision)),
    #("name", json.string(d.name)),
    #("description", json.string(d.description)),
    #("workspace", json.string(d.workspace)),
    #("model", json.nullable(d.model, json.string)),
    #("effort", json.nullable(d.effort, json.string)),
    #("source", json.string(d.source)),
  ])
}

pub fn encode(d: Definition) -> json.Json {
  let body = case d.body == d.instructions {
    True -> []
    False -> [#("body", json.string(d.body))]
  }
  json.object([
    #("id", json.string(d.id)),
    #("revision", json.int(d.revision)),
    #("name", json.string(d.name)),
    #("description", json.string(d.description)),
    #("workspace", json.string(d.workspace)),
    #("model", json.nullable(d.model, json.string)),
    #("effort", json.nullable(d.effort, json.string)),
    #("source", json.string(d.source)),
    #("instructions", json.string(d.instructions)),
    #("includes", json.array(d.includes, json.string)),
    #("archived", json.bool(d.archived)),
    ..body
  ])
}

pub fn definition_decoder() -> decode.Decoder(Definition) {
  use id <- decode.field("id", decode.string)
  use revision <- decode.field("revision", decode.int)
  use name <- decode.field("name", decode.string)
  use description <- decode.field("description", decode.string)
  use workspace <- decode.field("workspace", decode.string)
  use model <- decode.field("model", decode.optional(decode.string))
  use effort <- decode.field("effort", decode.optional(decode.string))
  use source <- decode.field("source", decode.string)
  use instructions <- decode.field("instructions", decode.string)
  use body <- decode.optional_field("body", instructions, decode.string)
  use includes <- decode.optional_field(
    "includes",
    [],
    decode.list(decode.string),
  )
  use archived <- decode.field("archived", decode.bool)
  decode.success(Definition(
    id,
    revision,
    name,
    description,
    workspace,
    model,
    effort,
    source,
    instructions,
    body,
    includes,
    archived,
  ))
}

pub fn error_message(e: Error) -> String {
  case e {
    Invalid(s) | Storage(s) -> s
    NotFound -> "persona not found"
  }
}

pub fn metadata_decoder() -> decode.Decoder(Metadata) {
  use id <- decode.field("id", decode.string)
  use revision <- decode.field("revision", decode.int)
  use name <- decode.field("name", decode.string)
  use description <- decode.field("description", decode.string)
  use workspace <- decode.field("workspace", decode.string)
  use model <- decode.field("model", decode.optional(decode.string))
  use effort <- decode.field("effort", decode.optional(decode.string))
  use source <- decode.field("source", decode.string)
  decode.success(Metadata(
    id,
    revision,
    name,
    description,
    workspace,
    model,
    effort,
    source,
  ))
}

/// The selected persona extension's catalog; it exposes no writes.
pub type Reader {
  Reader(
    list_metadata: fn(String) -> Result(List(Metadata), Error),
    get: fn(String, String) -> Result(Definition, Error),
  )
}

pub fn empty_reader() -> Reader {
  Reader(fn(_) { Ok([]) }, fn(_, _) { Error(NotFound) })
}

pub fn resolve(
  reader: Reader,
  workspace: String,
  selected: Option(String),
) -> Result(Option(Definition), Error) {
  case selected {
    None -> Ok(None)
    Some(id) ->
      case reader.get(workspace, id) {
        Ok(definition) -> Ok(Some(definition))
        Error(error) -> Error(error)
      }
  }
}
