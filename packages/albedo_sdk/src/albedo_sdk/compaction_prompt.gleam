//// Compaction instruction policies shared across prompt-value boundaries.

import albedo_sdk/http_api as api
import gleam/bool
import gleam/dynamic/decode
import gleam/json
import gleam/string

pub type Mode {
  Augment
  ReplaceSystem
}

pub type Policy {
  Policy(mode: Mode, instructions: String)
}

pub fn validate(policy: Policy) -> Result(Nil, String) {
  use <- bool.guard(
    when: string.code_unit_size(policy.instructions) > 32_768,
    return: Error("compaction instructions exceed 32768 UTF-8 bytes"),
  )
  use <- bool.guard(
    when: string.trim(policy.instructions) == "",
    return: Error("compaction instructions must not be whitespace-only"),
  )
  Ok(Nil)
}

pub fn encode(policy: Policy) -> json.Json {
  json.object([
    #("mode", json.string(mode_name(policy.mode))),
    #("instructions", json.string(policy.instructions)),
  ])
}

pub fn decoder() -> decode.Decoder(Policy) {
  api.object(["mode", "instructions"], {
    use mode <- decode.field("mode", mode_decoder())
    use instructions <- decode.field("instructions", decode.string)
    let policy = Policy(mode, instructions)
    case validate(policy) {
      Ok(Nil) -> decode.success(policy)
      Error(message) -> decode.failure(policy, message)
    }
  })
}

fn mode_decoder() -> decode.Decoder(Mode) {
  use value <- decode.then(decode.string)
  case value {
    "augment" -> decode.success(Augment)
    "replace_system" -> decode.success(ReplaceSystem)
    _ -> decode.failure(Augment, "compaction mode (augment or replace_system)")
  }
}

fn mode_name(mode: Mode) -> String {
  case mode {
    Augment -> "augment"
    ReplaceSystem -> "replace_system"
  }
}
