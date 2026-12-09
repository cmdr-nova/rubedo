//// Model-specific thinking policy for custom Anthropic gateways.

import albedo_anthropic/request as messages
import albedo_model as types
import albedo_models_dev as models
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

/// The thinking fields for the effort `supported_efforts` lists nearest the
/// one `request` asks for; none for an alias it lists none for.
pub fn fields(
  request: types.Request,
) -> Result(List(#(String, json.Json)), types.Error) {
  let effort = {
    use wanted <- option.then(request.options.effort)
    let catalogued = case
      models.lookup_provider("anthropic", claude_id(request.model))
    {
      Some(info) -> info.efforts
      None -> []
    }
    types.nearest_effort(wanted, supported_efforts(request.model, catalogued))
  }
  case effort, mode(request.model) {
    Some(effort), Some(Adaptive) ->
      Ok(messages.adaptive_thinking_fields(effort))
    Some(effort), Some(Budget(output_effort)) ->
      messages.budget_thinking_fields(request, effort, output_effort)
    _, _ -> Ok([])
  }
}

/// Catalog efforts are admitted only when the wire can encode them. Missing
/// metadata uses conservative adaptive defaults or the model's budget levels.
pub fn supported_efforts(
  model: String,
  catalogued: List(types.Effort),
) -> List(types.Effort) {
  case mode(model) {
    None -> []
    Some(Adaptive) if catalogued == [] -> [types.Low, types.Medium, types.High]
    Some(mode) -> {
      let allowed = case mode {
        Budget(True) -> [types.Low, types.Medium, types.High]
        Adaptive | Budget(False) -> [
          types.Minimal,
          types.Low,
          types.Medium,
          types.High,
          types.XHigh,
          types.Max,
        ]
      }
      case catalogued {
        [] -> allowed
        _ -> list.filter(catalogued, list.contains(allowed, _))
      }
    }
  }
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
    ["claude", family, major, ..rest] -> family_mode(family, major, rest)
    _ -> None
  }
}

fn family_mode(
  family: String,
  major: String,
  rest: List(String),
) -> Option(Mode) {
  use <- bool.guard(
    !list.contains(["sonnet", "opus", "haiku", "mythos", "fable"], family),
    None,
  )
  use major <- option.then(int.parse(major) |> option.from_result)
  use minor <- option.then(minor(rest))
  use <- bool.guard(major < 4 || major > 255, None)
  case is_adaptive(family, major, minor) {
    True -> Some(Adaptive)
    False -> Some(Budget(family == "opus" && major == 4 && minor >= 5))
  }
}

fn is_adaptive(family: String, major: Int, minor: Int) -> Bool {
  case family {
    "haiku" -> major > 5 || major == 5 && minor >= 5
    _ -> major > 4 || major == 4 && minor >= 6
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
