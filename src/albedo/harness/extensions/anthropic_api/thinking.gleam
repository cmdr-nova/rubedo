//// Model-specific thinking policy for custom Anthropic gateways.

import albedo/anthropic_api/request as messages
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
      let catalogued = case
        models.lookup_provider("anthropic", claude_id(request.model))
      {
        Some(info) -> info.efforts
        None -> []
      }
      use <- bool.guard(
        !list.contains(supported_efforts(request.model, catalogued), effort),
        Error(types.InvalidRequest("Unsupported Anthropic thinking effort")),
      )
      case mode(request.model) {
        Some(Adaptive) -> Ok(messages.adaptive_thinking_fields(effort))
        Some(Budget(output_effort)) ->
          budget_fields(request, effort, output_effort)
        None -> unsupported_alias()
      }
    }
  }
}

/// Catalog efforts are admitted only when the wire can encode them. Missing
/// metadata uses conservative adaptive defaults or the model's budget levels.
pub fn supported_efforts(
  model: String,
  catalogued: List(String),
) -> List(String) {
  case mode(model) {
    None -> []
    Some(Adaptive) if catalogued == [] -> ["low", "medium", "high"]
    Some(mode) -> {
      let allowed = case mode {
        Budget(True) -> ["low", "medium", "high"]
        Adaptive | Budget(False) -> [
          "minimal", "low", "medium", "high", "xhigh", "max",
        ]
      }
      case catalogued {
        [] -> allowed
        _ -> list.filter(catalogued, list.contains(allowed, _))
      }
    }
  }
}

fn unsupported_alias() -> Result(List(#(String, json.Json)), types.Error) {
  Error(types.InvalidRequest(
    "Thinking effort is not configured for this Anthropic model alias",
  ))
}

/// The Claude model a gateway's alias names, as the catalog spells it:
/// `anthropic/claude-…`, Bedrock's `us.anthropic.claude-…` and Vertex's
/// `claude-…@date` all name `claude-…`.
pub fn claude_id(model: String) -> String {
  let model = string.lowercase(model)
  let model = string.split(model, "/") |> list.last |> result.unwrap(model)
  let model =
    string.split(model, "anthropic.") |> list.last |> result.unwrap(model)
  case string.split_once(model, "@") {
    Ok(#(name, _)) -> name
    Error(_) -> model
  }
}

fn mode(model: String) -> Option(Mode) {
  case claude_id(model) |> string.replace(".", "-") |> string.split("-") {
    ["claude", "3", "7", "sonnet", ..] -> Some(Budget(False))
    ["claude", "mythos", "preview", ..] -> Some(Adaptive)
    ["claude", family, major, ..rest] -> {
      use <- bool.guard(
        !list.contains(["sonnet", "opus", "haiku", "mythos", "fable"], family),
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
