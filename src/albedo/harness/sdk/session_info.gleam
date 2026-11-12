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
