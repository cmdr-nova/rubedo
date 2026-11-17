//// Capability preferences: which skills, instruction files, and MCP servers
//// a session uses, where its own choices override the global defaults in
//// `capabilities.json`. This module holds the preferences, their validation,
//// and the precedence that decides each choice. The host loads them: core's
//// `capability_preferences` reads `capabilities.json` and the session's saved
//// choices, and hands a preparing extension its session's preferences as
//// `extension.Preparation.preferences`.

import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub type CapabilityKind {
  Skills
  Instructions
  Mcp
}

pub fn kind_name(kind: CapabilityKind) -> String {
  case kind {
    Skills -> "skills"
    Instructions -> "instructions"
    Mcp -> "mcp"
  }
}

pub fn parse_kind(name: String) -> Result(CapabilityKind, Nil) {
  case name {
    "skills" -> Ok(Skills)
    "instructions" -> Ok(Instructions)
    "mcp" -> Ok(Mcp)
    _ -> Error(Nil)
  }
}

pub opaque type Preferences {
  Unscoped
  Scoped(config: Dynamic, overrides: Dict(#(String, String), Bool))
}

/// No preferences: every choice is enabled. A selection that names nothing
/// to choose among reads none.
pub fn unscoped() -> Preferences {
  Unscoped
}

/// The preferences `config`, a decoded `capabilities.json`, and a session's
/// saved `overrides`, keyed by kind name and choice, make: one immutable
/// snapshot for a selection operation. The host builds it.
pub fn scoped(
  config: Dynamic,
  overrides: Dict(#(String, String), Bool),
) -> Preferences {
  Scoped(config, overrides)
}

/// Unspecified capabilities are enabled.
pub fn enabled(
  preferences: Preferences,
  kind: CapabilityKind,
  name: String,
) -> Result(Bool, String) {
  choices(preferences, kind, name)
  |> result.map(fn(choices) { choices.2 })
}

pub fn validate_preferences(preferences: Preferences) -> Result(Nil, String) {
  case preferences {
    Unscoped -> Ok(Nil)
    Scoped(config, _) -> validate(config)
  }
}

/// Preserve absent choices separately from their resolved enabled default.
/// Readers validate only the requested choice; persisted settings are validated
/// in full before a mutation or snapshot.
pub fn choices(
  preferences: Preferences,
  kind: CapabilityKind,
  name: String,
) -> Result(#(Option(Bool), Option(Bool), Bool), String) {
  case preferences {
    Unscoped -> Ok(#(None, None, True))
    Scoped(config, overrides) -> {
      let choice = {
        use named <- decode.optional_field(
          name,
          None,
          decode.map(decode.bool, Some),
        )
        decode.success(named)
      }
      let group =
        decode.optional_field(kind_name(kind), None, choice, decode.success)
      let override =
        dict.get(overrides, #(kind_name(kind), name)) |> option.from_result
      let decoder = {
        use global <- decode.optional_field("global", None, group)
        decode.success(#(
          global,
          override,
          option.unwrap(override, option.unwrap(global, True)),
        ))
      }
      decode.run(config, decoder)
      |> result.replace_error("invalid capabilities.json")
    }
  }
}

/// Validate every known capability group while allowing unrelated fields.
pub fn validate(config: Dynamic) -> Result(Nil, String) {
  use fields <- result.try(object(config))
  use global <- result.try(section(fields, "global"))
  validate_scope(global)
}

fn validate_scope(fields: Dict(String, Dynamic)) -> Result(Nil, String) {
  list.try_each([Skills, Instructions, Mcp], fn(kind) {
    use choices <- result.try(section(fields, kind_name(kind)))
    list.try_each(dict.values(choices), fn(value) {
      decode.run(value, decode.bool)
      |> result.replace_error("invalid settings")
      |> result.map(fn(_) { Nil })
    })
  })
}

fn object(value: Dynamic) -> Result(Dict(String, Dynamic), String) {
  decode.run(value, decode.dict(decode.string, decode.dynamic))
  |> result.replace_error("invalid settings")
}

fn section(
  fields: Dict(String, Dynamic),
  key: String,
) -> Result(Dict(String, Dynamic), String) {
  case dict.get(fields, key) {
    Error(_) -> Ok(dict.new())
    Ok(value) ->
      object(value) |> result.replace_error("invalid settings section")
  }
}
