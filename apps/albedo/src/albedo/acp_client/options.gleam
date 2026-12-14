//// The settings albedo asks of an agent's conversation: which of them differ
//// from what the agent reports, and so need a `session/set_config_option`.

import albedo/acp_client/wire.{type ConfigOption}
import gleam/list
import gleam/option.{type Option, None, Some}

/// One setting to hold a conversation to. A `required` one is sent whenever
/// it differs, so an agent that does not take the value refuses it and the
/// turn fails with what the agent said. One that is not is sent only when the
/// agent lists the value among the option's choices.
pub type Wanted {
  Wanted(option: String, value: String, required: Bool)
}

/// What a session asks of its agent: its model, the thought level of its
/// effort, and its profile's mode. None keeps the agent's own.
pub fn wanted(
  model: String,
  thought_level: Option(String),
  mode: Option(String),
) -> List(Wanted) {
  let optional = fn(option, value, required) {
    case value {
      Some(value) -> [Wanted(option, value, required)]
      None -> []
    }
  }
  list.flatten([
    [Wanted("model", model, True)],
    optional("thought_level", thought_level, False),
    optional("mode", mode, True),
  ])
}

/// The `#(option, value)` pairs to set, in `wanted`'s order. An option the
/// agent does not report is left alone: it has no such setting.
pub fn changes(
  live: List(ConfigOption),
  wanted: List(Wanted),
) -> List(#(String, String)) {
  list.filter_map(wanted, fn(want) {
    case list.find(live, fn(option) { option.id == want.option }) {
      Error(Nil) -> Error(Nil)
      Ok(option) -> {
        let offered =
          list.any(option.choices, fn(choice) { choice.value == want.value })
        case option.current == want.value, want.required || offered {
          False, True -> Ok(#(want.option, want.value))
          _, _ -> Error(Nil)
        }
      }
    }
  })
}

/// `live` after the agent accepted `value` for `option` without reporting
/// its options again.
pub fn applied(
  live: List(ConfigOption),
  option: String,
  value: String,
) -> List(ConfigOption) {
  list.map(live, fn(known) {
    case known.id == option {
      True -> wire.ConfigOption(..known, current: value)
      False -> known
    }
  })
}
