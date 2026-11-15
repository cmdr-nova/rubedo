//// Encoded response validation shared by the human service and reload.

import albedo_ext_personas/parser
import albedo_sdk/http_api as api
import albedo_sdk/personas as ledger
import gleam/json
import gleam/result

pub fn validate(definition: ledger.Definition) -> Result(Nil, String) {
  use _ <- result.try(budget(ledger.encode(definition)))
  budget(
    json.object([
      #("filename", json.string(definition.id <> ".md")),
      #("content", json.string(parser.export(definition))),
    ]),
  )
}

pub fn budget(body: json.Json) -> Result(Nil, String) {
  case api.encoded_size(body) <= api.response_limit - 128 {
    True -> Ok(Nil)
    False -> Error("persona resource exceeds encoded response budget")
  }
}
