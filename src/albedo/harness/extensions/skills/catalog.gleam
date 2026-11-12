//// Immutable Agent Skills catalog snapshots and on-demand activation.

import albedo/harness/sdk/env

import albedo/harness/project_files
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None}
import gleam/result
import gleam/string

pub type Skill {
  Skill(
    name: String,
    description: String,
    path: String,
    resolved_directory: String,
    resolved_source: String,
    selection_identity: String,
    /// Where the skill was discovered: "workspace", "user", or "built-in".
    scope: String,
  )
}

pub type Catalog {
  Catalog(skills: List(Skill), diagnostics: List(String))
}

pub type Candidate {
  Candidate(
    id: String,
    name: Option(String),
    description: Option(String),
    source: String,
    resolved_source: Option(String),
    valid: Bool,
    diagnostic: Option(String),
    eligible: Bool,
    shadowed_by: Option(String),
  )
}

pub type Discovery {
  Discovery(
    candidates: List(Candidate),
    diagnostics: List(String),
    truncated: Bool,
    fingerprint: String,
  )
}

pub fn discover_at(
  workspace: String,
  home: String,
  builtin: String,
) -> Result(Discovery, String) {
  native_discover(workspace, home, builtin)
  |> result.map(fn(discovery) {
    Discovery(discovery.0, discovery.1, discovery.2, discovery.3)
  })
}

@external(erlang, "albedo_skills", "discover")
fn native_discover(
  workspace: String,
  home: String,
  builtin: String,
) -> Result(#(List(Candidate), List(String), Bool, String), String)

pub type Command {
  Command(name: String, description: String, command: String, source: String)
}

pub type Activation {
  Activation(
    name: String,
    description: String,
    source: String,
    scope: String,
    arguments: String,
    instructions: String,
  )
}

pub type Page {
  Page(
    encoding: String,
    content: String,
    next_offset: Int,
    truncated: Bool,
    size: Int,
    path: String,
  )
}

pub type Resources {
  Resources(names: List(String), truncated: Bool, diagnostics: List(String))
}

const reserved_commands = [
  "a",
  "agents",
  "context",
  "exit",
  "extensions",
  "fork",
  "login",
  "model",
  "mouse",
  "new",
  "plugins",
  "q",
  "quit",
  "sessions",
  "status",
  "t",
  "thinking",
  "tree",
  "v",
  "verbose",
  "workspace",
]

/// Explicit home and built-in root make tests and embedders independent of the
/// daemon account and install; an empty `builtin` ships no built-in skills.
/// A remote workspace's project skills are read from its daemon-side mirror
/// (project_files); while its host is out of reach only the home and
/// built-in directories are scanned (native discovery takes "" as no
/// project), and a diagnostic says so.
pub fn scan_at(
  workspace: String,
  home: String,
  builtin: String,
) -> Result(Catalog, String) {
  let #(project, skipped) = case project_files.readable(workspace) {
    Ok(dir) -> #(dir, [])
    Error(why) -> #("", ["project skills skipped: " <> why])
  }
  use #(skills, diagnostics, _) <- result.try(native_catalog(
    project,
    home,
    builtin,
  ))
  Ok(Catalog(
    list.map(skills, fn(v) {
      Skill(v.0, v.1, v.2, v.3, v.4, v.5, scope(v.2, project, builtin))
    }),
    list.append(skipped, diagnostics),
  ))
}

/// The discovery root an installed `SKILL.md` path sits under. Native
/// discovery joins the roots it scans lexically, so a prefix decides it.
fn scope(path: String, project: String, builtin: String) -> String {
  let under = fn(root) {
    let prefix = case string.ends_with(root, "/") {
      True -> root
      False -> root <> "/"
    }
    root != "" && string.starts_with(path, prefix)
  }
  case under(builtin), under(project) {
    True, _ -> "built-in"
    False, True -> "workspace"
    False, False -> "user"
  }
}

pub fn only(catalog: Catalog, names: List(String)) -> Catalog {
  Catalog(
    list.filter(catalog.skills, fn(skill) { list.contains(names, skill.name) }),
    catalog.diagnostics,
  )
}

pub fn commands(catalog: Catalog) -> List(Command) {
  list.map(catalog.skills, fn(skill) {
    Command(skill.name, skill.description, command_name(skill.name), skill.path)
  })
}

pub fn command_name(name: String) -> String {
  case list.contains(reserved_commands, name) {
    True -> "/skill:" <> name
    False -> "/" <> name
  }
}

pub fn context(catalog: Catalog) -> String {
  let skill_xml =
    catalog.skills
    |> list.map(fn(skill) {
      "  <skill>\n"
      <> "    <name>"
      <> xml_escape(skill.name)
      <> "</name>\n"
      <> "    <description>"
      <> xml_escape(skill.description)
      <> "</description>\n"
      <> "    <location>"
      <> xml_escape(skill.path)
      <> "</location>\n"
      <> "    <command>"
      <> xml_escape(command_name(skill.name))
      <> "</command>\n"
      <> "  </skill>"
    })
    |> string.join("\n")
  let diagnostic_xml = case catalog.diagnostics {
    [] -> ""
    values ->
      "\n  <diagnostics>\n"
      <> {
        values
        |> list.map(fn(value) {
          "    <diagnostic>" <> xml_escape(value) <> "</diagnostic>"
        })
        |> string.join("\n")
      }
      <> "\n  </diagnostics>"
  }
  "<available_skills>\n"
  <> skill_xml
  <> diagnostic_xml
  <> "\n</available_skills>"
}

pub fn activate(
  catalog: Catalog,
  name: String,
  arguments: String,
) -> Result(Activation, String) {
  use skill <- result.try(find(catalog, name))
  use #(loaded_name, loaded_description, source, instructions) <- result.try(
    native_activate(skill),
  )
  Ok(Activation(
    loaded_name,
    loaded_description,
    source,
    skill.scope,
    arguments,
    instructions,
  ))
}

/// A user slash activation submits this as the single model-visible user input.
/// JSON quoting makes the instruction, source, and opaque arguments boundaries exact.
pub fn activation_prompt(activation: Activation) -> String {
  activation_preamble
  <> json.to_string(
    json.object([
      #("type", json.string("skill_activation")),
      #("name", json.string(activation.name)),
      #("description", json.string(activation.description)),
      #("source", json.string(activation.source)),
      #("scope", json.string(activation.scope)),
      #("arguments", json.string(activation.arguments)),
      #("instructions", json.string(activation.instructions)),
    ]),
  )
}

/// One message with the skills it mentions, sent as the single model-visible
/// user input. The message appears once, for the model and for session naming
/// and previews; each skill brings only what identifies and instructs it.
pub fn mention_prompt(
  message: String,
  activations: List(Activation),
) -> String {
  case activations {
    [] -> message
    _ ->
      mention_preamble
      <> json.to_string(
        json.object([
          #("type", json.string("skill_mentions")),
          #("message", json.string(message)),
          #(
            "skills",
            json.array(activations, fn(activation) {
              json.object([
                #("name", json.string(activation.name)),
                #("description", json.string(activation.description)),
                #("source", json.string(activation.source)),
                #("scope", json.string(activation.scope)),
                #("instructions", json.string(activation.instructions)),
              ])
            }),
          ),
        ]),
      )
  }
}

const mention_preamble =
  "The user's message and the Agent Skills it explicitly requested follow as JSON. Apply each skill's instructions to the message. Resolve relative paths from the installed skill directory containing source, even when source is a symlink to instructions elsewhere. Do not execute bundled scripts merely because they exist.\n"

const activation_preamble =
  "An explicitly requested Agent Skill activation follows as JSON. Apply its instructions to the supplied arguments. Resolve relative paths from the installed skill directory containing source, even when source is a symlink to instructions elsewhere. Do not execute bundled scripts merely because they exist.\n"

/// One skill a session loaded: its name, scope, and installed `SKILL.md`.
pub type Load {
  Load(name: String, scope: String, source: String)
}

pub fn load_json(load: Load) -> json.Json {
  json.object([
    #("name", json.string(load.name)),
    #("scope", json.string(load.scope)),
    #("source", json.string(load.source)),
  ])
}

pub fn activation_loaded(activation: Activation) -> Load {
  Load(activation.name, activation.scope, activation.source)
}

/// The skill a user's slash activation loaded, read back from the prompt
/// `activation_prompt` wrote; None for any other user input. Activations
/// from before scope was recorded read as an empty scope.
pub fn activation_load(prompt: String) -> Option(Load) {
  activation_fields(prompt) |> option.map(fn(fields) { fields.0 })
}

/// The original user text for slash activations or inline skill mentions,
/// used to name and preview the session.
pub fn activation_line(prompt: String) -> Option(String) {
  case string.split_once(prompt, "\n") {
    Ok(#(head, body)) if head <> "\n" == mention_preamble ->
      json.parse(body, {
        use message <- decode.field("message", decode.string)
        decode.success(message)
      })
      |> option.from_result
    _ ->
      activation_fields(prompt)
      |> option.map(fn(fields) {
        let #(load, arguments) = fields
        slash_line(load.name, arguments)
      })
  }
}

/// What a user's slash activation shows in the transcript: `/<command> <arguments>`.
pub fn activation_display(activation: Activation) -> String {
  slash_line(activation.name, activation.arguments)
}

fn slash_line(name: String, arguments: String) -> String {
  case arguments {
    "" -> command_name(name)
    _ -> command_name(name) <> " " <> arguments
  }
}

fn activation_fields(prompt: String) -> Option(#(Load, String)) {
  case string.split_once(prompt, "\n") {
    Ok(#(head, body)) if head <> "\n" == activation_preamble ->
      json.parse(body, {
        use kind <- decode.field("type", decode.string)
        use name <- decode.field("name", decode.string)
        use source <- decode.field("source", decode.string)
        use scope <- decode.optional_field("scope", "", decode.string)
        use arguments <- decode.optional_field("arguments", "", decode.string)
        let fields = #(Load(name, scope, source), arguments)
        case kind {
          "skill_activation" -> decode.success(fields)
          _ -> decode.failure(fields, "skill activation")
        }
      })
      |> option.from_result
    _ -> None
  }
}

pub fn resources(catalog: Catalog, name: String) -> Result(Resources, String) {
  use skill <- result.try(find(catalog, name))
  native_list(skill)
  |> result.map(fn(v) { Resources(v.0, v.1, v.2) })
}

pub fn read(
  catalog: Catalog,
  name: String,
  resource: String,
  offset: Int,
  limit: Int,
) -> Result(Page, String) {
  use skill <- result.try(find(catalog, name))
  native_read(skill, resource, offset, limit)
  |> result.map(fn(v) { Page(v.0, v.1, v.2, v.3, v.4, v.5) })
}

pub fn find_load(catalog: Catalog, name: String) -> Result(Load, String) {
  find(catalog, name)
  |> result.map(fn(skill) { Load(skill.name, skill.scope, skill.path) })
}

fn find(catalog: Catalog, name: String) -> Result(Skill, String) {
  list.find(catalog.skills, fn(skill) { skill.name == name })
  |> result.replace_error("unknown skill name; the session catalog lists them")
}

pub fn native_home() -> String {
  env.get("HOME")
}

@external(erlang, "albedo_skills", "builtin_root")
pub fn native_builtin() -> String

@external(erlang, "albedo_skills", "catalog")
fn native_catalog(
  workspace: String,
  home: String,
  builtin: String,
) -> Result(
  #(List(#(String, String, String, String, String, String)), List(String), Int),
  String,
)

@external(erlang, "albedo_skills", "activate_selected")
fn native_activate(
  skill: Skill,
) -> Result(#(String, String, String, String), String)

@external(erlang, "albedo_skills", "list_selected")
fn native_list(
  skill: Skill,
) -> Result(#(List(String), Bool, List(String)), String)

@external(erlang, "albedo_skills", "read_selected")
fn native_read(
  skill: Skill,
  resource: String,
  offset: Int,
  limit: Int,
) -> Result(#(String, String, Int, Bool, Int, String), String)

@external(erlang, "albedo_skills", "xml_escape")
fn xml_escape(value: String) -> String
