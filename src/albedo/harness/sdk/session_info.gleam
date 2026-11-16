//// Session metadata and persisted stage values, shared without storage access.

import albedo/openai_api/types
import gleam/option.{type Option}

pub type Info {
  Info(
    id: String,
    title: String,
    cwd: String,
    provider: String,
    model: String,
    protocol: types.Protocol,
    stage: Stage,
    last_assistant_at: Option(Int),
    effort: Option(String),
    fast: Bool,
    cyber_access: Option(String),
  )
}

/// Persisted session stage. Interrupted and Importing are not resumable;
/// Importing identifies rows inserted by a transfer before activation.
pub type Stage {
  Idle
  Model
  Tool
  Interrupted
  Importing
}

/// The stored and reported spelling of a stage.
pub fn stage_name(stage: Stage) -> String {
  case stage {
    Idle -> "idle"
    Model -> "model"
    Tool -> "tool"
    Interrupted -> "interrupted"
    Importing -> "importing"
  }
}

pub fn parse_stage(name: String) -> Result(Stage, Nil) {
  case name {
    "idle" -> Ok(Idle)
    "model" -> Ok(Model)
    "tool" -> Ok(Tool)
    "interrupted" -> Ok(Interrupted)
    "importing" -> Ok(Importing)
    _ -> Error(Nil)
  }
}

/// `stage` as an SQL literal.
pub fn stage_sql(stage: Stage) -> String {
  "'" <> stage_name(stage) <> "'"
}
