//// Model-specific thinking policy for custom Anthropic gateways.

import albedo/harness/extensions/models/catalogue as models
import albedo/openai_api/types
import gleam/bool
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Unknown aliases need a supported model identity before effort can be sent.
type Mode {
  Adaptive
  Budget(output_effort: Bool)
}

pub fn fields(
  request: types.Request,
) -> Result(List(#(String, json.Json)), types.Error) {
  case request.options.effort {
    None -> Ok([])
    Some(effort) -> {
      let model = string.lowercase(request.model)
      case models.lookup_provider("anthropic", request.model) {
        Some(info) if info.efforts != [] -> {
          use <- bool.guard(
            !list.contains(info.efforts, effort),
            Error(types.InvalidRequest(
              "Unsupported catalogued Anthropic thinking effort",
            )),
          )
          case budget(model), adaptive(model) {
            True, _ -> budget_fields(request, effort, output_effort(model))
            False, True -> adaptive_fields(effort)
            _, _ -> unsupported_alias()
          }
        }
        Some(_) | None -> {
          case adaptive(model) {
            True -> adaptive_fields(effort)
            False -> known_budget(request, model, effort)
          }
        }
      }
    }
  }
}

/// Supported effort levels for model admission. Wire policy reads raw metadata
/// separately, so budget levels never become an adaptive capability.
pub fn supported_efforts(model: String) -> List(String) {
  let model = string.lowercase(model)
  case budget(model), adaptive(model) {
    True, _ -> budget_efforts(model)
    False, True -> ["low", "medium", "high"]
    _, _ -> []
  }
}

// Effort metadata does not identify the thinking mode. Sonnet and Opus use
// adaptive thinking from 4.6. Haiku uses adaptive thinking from 5.5.
fn adaptive(model: String) -> Bool {
  mode(model) == Some(Adaptive)
}

pub fn budget_efforts(model: String) -> List(String) {
  case mode(string.lowercase(model)) {
    Some(Budget(True)) -> ["low", "medium", "high"]
    Some(Budget(False)) -> ["minimal", "low", "medium", "high", "xhigh", "max"]
    _ -> []
  }
}

fn unsupported_alias() -> Result(List(#(String, json.Json)), types.Error) {
  Error(types.InvalidRequest(
    "Thinking effort is not configured for this Anthropic model alias",
  ))
}

fn known_budget(
  request: types.Request,
  model: String,
  effort: String,
) -> Result(List(#(String, json.Json)), types.Error) {
  case budget(model) {
    True -> budget_fields(request, effort, output_effort(model))
    False -> unsupported_alias()
  }
}

fn budget(model: String) -> Bool {
  case mode(model) {
    Some(Budget(_)) -> True
    _ -> False
  }
}

fn output_effort(model: String) -> Bool {
  mode(model) == Some(Budget(True))
}

fn mode(model: String) -> Option(Mode) {
  case
    model |> string.lowercase |> string.replace(".", "-") |> string.split("-")
  {
    ["claude", "3", "7", "sonnet", ..] -> Some(Budget(False))
    ["claude", family, major, ..rest] -> {
      use <- bool.guard(
        !list.contains(["sonnet", "opus", "haiku"], family),
        None,
      )
      use major <- option.then(int.parse(major) |> option.from_result)
      use minor <- option.then(minor(rest))
      use <- bool.guard(major < 4 || major > 255, None)
      let adaptive = case family {
        "haiku" -> major > 5 || major == 5 && minor >= 5
        _ -> major > 4 || major == 4 && minor >= 6
      }
      case adaptive {
        True -> Some(Adaptive)
        False -> Some(Budget(family == "opus" && major == 4 && minor >= 5))
      }
    }
    _ -> None
  }
}

// Revision components stop at 255. Dated canonical ids therefore retain the
// version before the date instead of treating the date as a minor revision.
fn minor(parts: List(String)) -> Option(Int) {
  case parts {
    [] -> Some(0)
    [part, ..] ->
      case int.parse(part) {
        Ok(value) if value >= 0 && value <= 255 -> Some(value)
        _ -> Some(0)
      }
  }
}

fn adaptive_fields(
  effort: String,
) -> Result(List(#(String, json.Json)), types.Error) {
  use <- bool.guard(
    !list.contains(["minimal", "low", "medium", "high", "xhigh", "max"], effort),
    Error(types.InvalidRequest("Unsupported adaptive Anthropic thinking effort")),
  )
  Ok([
    #(
      "thinking",
      json.object([
        #("type", json.string("adaptive")),
        #("display", json.string("summarized")),
      ]),
    ),
    #("output_config", json.object([#("effort", json.string(effort))])),
  ])
}

fn budget_fields(
  request: types.Request,
  effort: String,
  output_effort: Bool,
) -> Result(List(#(String, json.Json)), types.Error) {
  use <- bool.guard(
    case request.options.tool_choice {
      Some(types.AnyTool) | Some(types.NamedTool(_)) -> True
      _ -> False
    },
    Error(types.InvalidRequest(
      "Budgeted Anthropic thinking does not support forced tool_choice (any or tool); use auto or none",
    )),
  )
  use desired <- result.try(case effort {
    "minimal" -> Ok(1024)
    "low" -> Ok(4096)
    "medium" -> Ok(8192)
    "high" -> Ok(16_384)
    "xhigh" | "max" -> Ok(32_768)
    _ ->
      Error(types.InvalidRequest(
        "Unsupported budgeted Anthropic thinking effort",
      ))
  })
  use max_tokens <- result.try(types.required_output_limit(
    request,
    "Anthropic Messages",
  ))
  // Reserve output capacity after thinking, without changing the caller's cap.
  let tokens = int.min(desired, max_tokens - 4000)
  use <- bool.guard(
    tokens < 1024,
    Error(types.InvalidRequest(
      "Budgeted Anthropic thinking requires max_tokens of at least 5024",
    )),
  )
  let fields = [
    #(
      "thinking",
      json.object([
        #("type", json.string("enabled")),
        #("budget_tokens", json.int(tokens)),
      ]),
    ),
  ]
  Ok(case output_effort {
    True -> [
      #("output_config", json.object([#("effort", json.string(effort))])),
      ..fields
    ]
    False -> fields
  })
}
