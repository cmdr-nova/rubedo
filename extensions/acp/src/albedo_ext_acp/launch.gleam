//// Turns a saved profile's `agent` object into a launch: its executable
//// found, and its environment references read.

import albedo_env
import albedo_ports
import albedo_sdk/extension
import albedo_sdk/profiles.{type Agent, FromEnvironment, Literal}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// The launch `profile` asks for, read against the daemon's environment and
/// its `PATH`.
pub fn from_profile(
  profile: profiles.Provider,
) -> Result(extension.AgentLaunch, String) {
  case profile.agent {
    Some(agent) ->
      resolve(agent, albedo_env.lookup, albedo_ports.find_executable)
    None ->
      Error(
        "profile "
        <> profile.name
        <> " names no agent. Add an `agent` object with its `command` to the profile in config.json",
      )
  }
}

/// `agent` as a launch. `variable` reads an environment variable and `find`
/// the path of an executable. A program that is not found, or a reference to
/// an unset variable, is an error that names it.
pub fn resolve(
  agent: Agent,
  variable: fn(String) -> Option(String),
  find: fn(String) -> Result(String, Nil),
) -> Result(extension.AgentLaunch, String) {
  use #(program, arguments) <- result.try(case agent.command {
    [program, ..arguments] -> Ok(#(program, arguments))
    [] -> Error("the agent command is empty")
  })
  use executable <- result.try(
    find(program)
    |> result.replace_error(
      "agent program "
      <> program
      <> " was not found. Install it, or give its full path as the first item of the profile's agent command",
    ),
  )
  use environment <- result.map(
    list.try_map(agent.env, fn(entry) {
      let #(name, value) = entry
      case value {
        Literal(value) -> Ok(#(name, value))
        FromEnvironment(source) ->
          variable(source)
          |> option.to_result(
            "agent variable "
            <> name
            <> " reads "
            <> source
            <> ", which is not set in the daemon's environment",
          )
          |> result.map(fn(value) { #(name, value) })
      }
    }),
  )
  extension.AgentLaunch(
    executable:,
    arguments:,
    environment:,
    mode: agent.mode,
    flavor: agent.flavor,
  )
}
