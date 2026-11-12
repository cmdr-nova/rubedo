//// Bounded local subprocess execution for credential helpers.

import gleam/option.{type Option}

/// Run a local command with the usage driver's environment allowlist, stdout
/// cap and timeout cap. Status 126 includes unavailable commands and timeouts.
@external(erlang, "albedo_usage_core", "run_command")
pub fn execute(
  program: String,
  args: List(String),
  stdin: Option(String),
  timeout_ms: Option(Int),
) -> #(Int, String)

/// Run a trusted credential helper with explicit port environment overrides.
/// An empty list retains the inherited environment.
@external(erlang, "albedo_usage_core", "run_command")
pub fn run_with_environment(
  program: String,
  args: List(String),
  stdin: Option(String),
  timeout_ms: Option(Int),
  environment: List(#(String, String)),
) -> #(Int, String)
